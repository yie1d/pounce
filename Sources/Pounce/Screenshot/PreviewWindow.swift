import AppKit
import Carbon
import PounceCore

/// 框完以后的预览卡片（照 Shottr 的 Preview 模式）：图已经复制好，卡片浮在截图的地方，一直留到你关掉。
/// 左上角 ✕ 关闭，顶上中间的点可以拖动卡片；下面一排：编辑、复制、保存、识字、翻译、钉住。
/// 双击图也是编辑；把图拖出去就是一个 PNG 文件；Esc 关掉。
@MainActor
final class PreviewWindow: NSObject {
    let image: CGImage
    let scale: CGFloat
    /// 图在屏幕上原来的位置（全局点坐标）
    let frame: CGRect
    private let panel: PreviewPanel
    private let onClose: (PreviewWindow) -> Void
    private weak var imageView: NSView?

    static let top: CGFloat = 22, bottom: CGFloat = 36, side: CGFloat = 6
    static let maxImage = NSSize(width: 372, height: 280)

    init(image: CGImage, scale: CGFloat, frame: CGRect, onClose: @escaping (PreviewWindow) -> Void) {
        self.image = image; self.scale = scale; self.frame = frame; self.onClose = onClose
        let fit = min(1, Self.maxImage.width / frame.width, Self.maxImage.height / frame.height)
        let shown = NSSize(width: max(1, frame.width * fit), height: max(1, frame.height * fit))
        let cardW = max(shown.width, 186) + Self.side * 2
        let size = NSSize(width: cardW, height: Self.top + shown.height + Self.bottom)
        // 卡片放在截图的位置上（中心对齐），放不下就挪进屏幕
        let screen = NSScreen.screens.first { NSMouseInRect(NSPoint(x: frame.midX, y: frame.midY), $0.frame, false) } ?? NSScreen.main
        let vf = screen?.visibleFrame ?? frame
        var o = NSPoint(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2)
        o.x = min(max(o.x, vf.minX + 8), vf.maxX - size.width - 8)
        o.y = min(max(o.y, vf.minY + 8), vf.maxY - size.height - 8)
        panel = PreviewPanel(contentRect: NSRect(origin: o, size: size), styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.owner = self
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        let card = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        card.material = .hudWindow
        card.blendingMode = .behindWindow
        card.state = .active
        card.appearance = NSAppearance(named: .darkAqua)
        card.wantsLayer = true
        card.layer?.cornerRadius = 12
        card.layer?.masksToBounds = true
        card.layer?.borderWidth = 1
        card.layer?.borderColor = NSColor.white.withAlphaComponent(0.18).cgColor

        // 顶上：左边关闭，中间拖动的点
        let close = PreviewButton(symbol: "xmark", tip: "关闭  Esc", size: 10, weight: .bold) { [weak self] in self?.close() }
        close.frame = NSRect(x: 5, y: size.height - Self.top + 2, width: 18, height: 18)
        card.addSubview(close)
        let grip = GripView(frame: NSRect(x: size.width / 2 - 20, y: size.height - Self.top + 4, width: 40, height: 14))
        card.addSubview(grip)

        // 中间：图（圆角）
        let area = NSRect(x: Self.side, y: Self.bottom, width: size.width - Self.side * 2, height: shown.height)
        let iv = PreviewImageView(frame: NSRect(x: area.midX - shown.width / 2, y: area.minY, width: shown.width, height: shown.height))
        iv.owner = self
        card.addSubview(iv)
        imageView = iv

        // 下面：一排按钮，平均分开
        let buttons: [(String, String, () -> Void)] = [
            ("pencil", "编辑  ⌘E（或双击图）", { [weak self] in self?.edit() }),
            ("doc.on.doc", "复制  ⌘C", { [weak self] in self?.copyImage() }),
            ("square.and.arrow.down", "保存  ⌘S", { [weak self] in self?.save() }),
            ("text.viewfinder", "识字  ⌘O", { [weak self] in self?.ocr() }),
            ("character.bubble", "识字并翻译  ⌘T", { [weak self] in self?.translate() }),
            ("pin", "钉在屏幕上  ⌘P", { [weak self] in self?.pin() }),
        ]
        let slot = (size.width - Self.side * 2) / CGFloat(buttons.count)
        for (i, (sym, tip, f)) in buttons.enumerated() {
            let b = PreviewButton(symbol: sym, tip: tip, size: 14, weight: .regular, f)
            b.frame = NSRect(x: Self.side + slot * CGFloat(i) + (slot - 28) / 2, y: 4, width: 28, height: 28)
            card.addSubview(b)
        }
        panel.contentView = card
    }

    func show() { panel.orderFrontRegardless(); panel.makeKey() }

    func close() {
        panel.orderOut(nil)
        onClose(self)
    }

    var feature: ScreenshotFeature { Features.shared.screenshot }

    func copyImage() { feature.copy(image) }
    func save() { feature.save(image) }
    func ocr() { feature.recognize(image, translate: false) }
    func translate() { feature.recognize(image, translate: true) }
    /// 钉在卡片现在的位置：原大小，左上角对齐卡片里图的左上角，放不下就挪进屏幕
    func pin() {
        var r = NSRect(origin: .zero, size: frame.size)
        if let iv = imageView, let w = iv.window {
            let shown = w.convertToScreen(iv.convert(iv.bounds, to: nil))
            r.origin = NSPoint(x: shown.minX, y: shown.maxY - r.height)
            let vf = (w.screen ?? NSScreen.main)?.visibleFrame ?? r
            r.origin.x = min(max(r.minX, vf.minX), max(vf.minX, vf.maxX - r.width))
            r.origin.y = min(max(r.minY, vf.minY), max(vf.minY, vf.maxY - r.height))
        } else {
            r = frame
        }
        feature.pin(image, frame: r)
        close()
    }
    func edit() { feature.openEditor(image: image, scale: scale, frame: frame); close() }

    /// 拖出去用的临时 PNG
    func fileForDrag() -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Pounce \(f.string(from: Date())).png")
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]), (try? data.write(to: url)) != nil else { return nil }
        return url
    }
}

final class PreviewPanel: NSPanel {
    weak var owner: PreviewWindow?
    override var canBecomeKey: Bool { true }

    override func keyDown(with e: NSEvent) {
        MainActor.assumeIsolated {
            if Int(e.keyCode) == kVK_Escape { owner?.close(); return }
            super.keyDown(with: e)
        }
    }

    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        MainActor.assumeIsolated {
            let mods = e.modifierFlags.intersection([.command, .shift, .option, .control])
            guard mods == .command, let o = owner else { return super.performKeyEquivalent(with: e) }
            switch Int(e.keyCode) {
            case kVK_ANSI_C: o.copyImage()
            case kVK_ANSI_S: o.save()
            case kVK_ANSI_O: o.ocr()
            case kVK_ANSI_T: o.translate()
            case kVK_ANSI_P: o.pin()
            case kVK_ANSI_E: o.edit()
            case kVK_ANSI_W: o.close()
            default: return super.performKeyEquivalent(with: e)
            }
            return true
        }
    }
}

/// 卡片里的图：圆角；双击编辑，拖出去是文件
final class PreviewImageView: NSView, NSDraggingSource {
    weak var owner: PreviewWindow?
    private var downAt: NSPoint?

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 7
        layer?.masksToBounds = true
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    override func draw(_ dirty: NSRect) {
        MainActor.assumeIsolated {
            guard let ctx = NSGraphicsContext.current?.cgContext, let img = owner?.image else { return }
            ctx.interpolationQuality = .high
            ctx.draw(img, in: bounds)
        }
    }

    override func mouseDown(with e: NSEvent) {
        MainActor.assumeIsolated {
            window?.makeKey()
            if e.clickCount >= 2 { owner?.edit(); return }
            downAt = e.locationInWindow
        }
    }

    override func mouseDragged(with e: NSEvent) {
        MainActor.assumeIsolated {
            guard let a = downAt, hypot(e.locationInWindow.x - a.x, e.locationInWindow.y - a.y) > 4,
                  let o = owner, let url = o.fileForDrag() else { return }
            downAt = nil
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: NSImage(cgImage: o.image, size: bounds.size))
            beginDraggingSession(with: [item], event: e, source: self)
        }
    }

    override func mouseUp(with e: NSEvent) { downAt = nil }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation { .copy }
}

/// 顶上中间的 2×4 个小点，提示能拖
final class GripView: NSView {
    override var mouseDownCanMoveWindow: Bool { true }
    override func draw(_ dirty: NSRect) {
        NSColor.white.withAlphaComponent(0.4).setFill()
        for row in 0..<2 {
            for col in 0..<4 {
                let x = bounds.midX - 12 + CGFloat(col) * 8, y = bounds.midY - 3 + CGFloat(row) * 5
                NSBezierPath(ovalIn: NSRect(x: x - 1.25, y: y - 1.25, width: 2.5, height: 2.5)).fill()
            }
        }
    }
}

/// 图标按钮：鼠标停上去有浅色底，一会儿后下面浮出说明和快捷键（系统的 toolTip 在 Pounce 不在前台时不出来）
final class PreviewButton: NSButton {
    private let run: () -> Void
    let hint: String
    /// 选中时的底色（工具栏里当前工具用）；鼠标移开后回到它
    var baseBackground: CGColor? { didSet { layer?.backgroundColor = baseBackground } }

    init(symbol: String, tip: String, size: CGFloat, weight: NSFont.Weight, _ f: @escaping () -> Void) {
        run = f
        hint = tip
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: symbol, accessibilityDescription: tip)?.withSymbolConfiguration(.init(pointSize: size, weight: weight))
        imagePosition = .imageOnly
        isBordered = false
        setAccessibilityLabel(tip)
        contentTintColor = NSColor.white.withAlphaComponent(0.85)
        wantsLayer = true
        layer?.cornerRadius = 7
        target = self
        action = #selector(tapped)
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with e: NSEvent) {
        layer?.backgroundColor = NSColor.gray.withAlphaComponent(0.22).cgColor
        MainActor.assumeIsolated { HoverHint.show(hint, under: self) }
    }
    override func mouseExited(with e: NSEvent) {
        layer?.backgroundColor = baseBackground
        MainActor.assumeIsolated { HoverHint.hide() }
    }

    @objc private func tapped() { MainActor.assumeIsolated { HoverHint.hide(); run() } }
}

/// 按钮下面的小说明条（一次只有一个）
@MainActor
enum HoverHint {
    private static var panel: NSPanel?
    private static var pending: DispatchWorkItem?

    static func show(_ text: String, under view: NSView) {
        pending?.cancel()
        let w = DispatchWorkItem { [weak view] in if let view { present(text, under: view) } }
        pending = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    static func hide() {
        pending?.cancel()
        pending = nil
        panel?.orderOut(nil)
    }

    private static func present(_ text: String, under view: NSView) {
        guard let win = view.window else { return }
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 16, height: 22)
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.hasShadow = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return p
        }()
        panel = p
        p.level = NSWindow.Level(rawValue: max(win.level.rawValue, NSWindow.Level.floating.rawValue) + 1)
        let bg = NSView(frame: NSRect(origin: .zero, size: size))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.85).cgColor
        bg.layer?.cornerRadius = 5
        label.frame.origin = NSPoint(x: 8, y: (size.height - label.frame.height) / 2)
        bg.addSubview(label)
        p.contentView = bg
        let r = win.convertToScreen(view.convert(view.bounds, to: nil))
        let vf = win.screen?.visibleFrame ?? r
        var o = NSPoint(x: r.midX - size.width / 2, y: r.minY - size.height - 4)
        if o.y < vf.minY { o.y = r.maxY + 4 }
        o.x = min(max(o.x, vf.minX + 2), vf.maxX - size.width - 2)
        p.setFrame(NSRect(origin: o, size: size), display: true)
        p.orderFrontRegardless()
    }
}
