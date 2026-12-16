import AppKit
import Carbon

/// 钉在屏幕上的截图：一直在最上面。拖动移动，滚轮 / 双指捏缩放，双击或 Esc 关掉，⌘C 复制，右键菜单。
@MainActor
final class PinWindow: NSObject {
    let image: CGImage
    private let panel: PinPanel
    private let onClose: (PinWindow) -> Void
    private let baseSize: NSSize
    private var zoom: CGFloat = 1

    init(image: CGImage, frame: NSRect, onClose: @escaping (PinWindow) -> Void) {
        self.image = image
        self.onClose = onClose
        baseSize = frame.size
        panel = PinPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        super.init()
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        let v = PinView(image: image)
        v.owner = self
        panel.contentView = v
        panel.owner = self
    }

    func show() { panel.orderFrontRegardless(); panel.makeKey() }

    func close() {
        panel.orderOut(nil)
        onClose(self)
    }

    /// 以 anchor（窗口里的点）为中心缩放
    func zoom(by f: CGFloat, around anchor: NSPoint) {
        let z = min(max(zoom * f, 0.2), 8)
        guard z != zoom else { return }
        let old = panel.frame
        let size = NSSize(width: baseSize.width * z, height: baseSize.height * z)
        let rx = anchor.x / old.width, ry = anchor.y / old.height
        let origin = NSPoint(x: old.minX + anchor.x - size.width * rx, y: old.minY + anchor.y - size.height * ry)
        zoom = z
        panel.setFrame(NSRect(origin: origin, size: size), display: true)
    }

    func copyImage() {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))])
        Toast.show("已复制截图")
    }

    func menu() -> NSMenu {
        let m = NSMenu()
        m.addItem(item("复制", #selector(menuCopy)))
        m.addItem(item("保存", #selector(menuSave)))
        let op = NSMenuItem(title: "透明度", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for v in [100, 80, 60, 40] {
            let it = item("\(v)%", #selector(menuOpacity(_:)))
            it.tag = v
            it.state = Int((panel.alphaValue * 100).rounded()) == v ? .on : .off
            sub.addItem(it)
        }
        op.submenu = sub
        m.addItem(op)
        m.addItem(item("原始大小", #selector(menuResetZoom)))
        m.addItem(.separator())
        m.addItem(item("关闭", #selector(menuClose)))
        return m
    }

    private func item(_ t: String, _ sel: Selector) -> NSMenuItem {
        let it = NSMenuItem(title: t, action: sel, keyEquivalent: "")
        it.target = self
        return it
    }

    @objc func menuCopy() { copyImage() }
    @objc func menuSave() { Features.shared.screenshot.save(image) }
    @objc func menuOpacity(_ it: NSMenuItem) { panel.alphaValue = CGFloat(it.tag) / 100 }
    @objc func menuClose() { close() }
    @objc func menuResetZoom() {
        let c = NSPoint(x: panel.frame.width / 2, y: panel.frame.height / 2)
        zoom(by: 1 / zoom, around: c)
    }
}

final class PinPanel: NSPanel {
    weak var owner: PinWindow?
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
            if mods == .command, Int(e.keyCode) == kVK_ANSI_C { owner?.copyImage(); return true }
            if mods == .command, Int(e.keyCode) == kVK_ANSI_W { owner?.close(); return true }
            return super.performKeyEquivalent(with: e)
        }
    }
}

final class PinView: NSView {
    let image: CGImage
    weak var owner: PinWindow?

    init(image: CGImage) {
        self.image = image
        super.init(frame: .zero)
        wantsLayer = true
        layer?.borderWidth = 1
        layer?.borderColor = NSColor.white.withAlphaComponent(0.6).cgColor
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    override var mouseDownCanMoveWindow: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirty: NSRect) {
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: bounds)
    }

    override func mouseDown(with e: NSEvent) {
        MainActor.assumeIsolated {
            if e.clickCount >= 2 { owner?.close(); return }
            window?.makeKey()
        }
        super.mouseDown(with: e)
    }

    override func rightMouseDown(with e: NSEvent) {
        MainActor.assumeIsolated {
            guard let m = owner?.menu() else { return }
            NSMenu.popUpContextMenu(m, with: e, for: self)
        }
    }

    override func scrollWheel(with e: NSEvent) {
        MainActor.assumeIsolated {
            let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY / 120 : e.scrollingDeltaY / 6
            guard dy != 0 else { return }
            owner?.zoom(by: 1 + max(min(dy, 0.5), -0.5), around: convert(e.locationInWindow, from: nil))
        }
    }

    override func magnify(with e: NSEvent) {
        MainActor.assumeIsolated {
            owner?.zoom(by: 1 + e.magnification, around: convert(e.locationInWindow, from: nil))
        }
    }
}
