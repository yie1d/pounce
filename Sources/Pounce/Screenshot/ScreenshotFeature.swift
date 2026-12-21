import AppKit
import ScreenCaptureKit
import UniformTypeIdentifiers
import PounceCore

/// 截图（⌘⇧A）：冻屏 -> 框选 -> 复制并原地出预览卡片 -> 编辑 / 保存 / 识字 / 翻译 / 钉住。交互照 Shottr 的 Preview 模式。
/// 先把每块屏幕截一张整图冻住，再在上面框选（照 capcap、TRex），框出来的就是按下热键那一刻的画面。
@MainActor
final class ScreenshotFeature {
    private var session: CaptureSession?
    private var pins: [PinWindow] = []
    private var editor: EditorController?
    private var preview: PreviewWindow?
    private var starting = false

    var config: Config { Features.shared.engine?.config ?? Config() }

    // MARK: 开始

    func start() {
        guard session == nil, !starting else { return }
        guard CGPreflightScreenCaptureAccess() else {
            CGRequestScreenCaptureAccess()
            Features.shared.notify("截图要「屏幕录制」权限：系统设置 → 隐私与安全性 → 屏幕录制 → 打开 Pounce，然后重启 Pounce。")
            return
        }
        starting = true
        let windows = WindowList.current()
        Task { @MainActor in
            defer { starting = false }
            do {
                let shots = try await Snapshot.captureAllScreens()
                guard !shots.isEmpty else { return }
                let s = CaptureSession(shots: shots, windows: windows, feature: self)
                session = s
                s.show()
            } catch {
                Features.shared.notify("截图失败：\(error.localizedDescription)")
            }
        }
    }

    func sessionEnded() { session = nil }

    /// 框完：先复制（和 Shottr 的「截完自动复制」一样），再出预览卡片；上一张的卡片换掉
    func captured(image: CGImage, scale: CGFloat, frame: CGRect) {
        copy(image)
        preview?.close()
        let p = PreviewWindow(image: image, scale: scale, frame: frame) { [weak self] w in
            if self?.preview === w { self?.preview = nil }
        }
        preview = p
        p.show()
    }

    // MARK: 编辑窗口（只有一个；新截图替换旧的）

    func openEditor(image: CGImage, scale: CGFloat, frame: CGRect) {
        editor?.window.orderOut(nil)
        let e = EditorController(image: image, scale: scale, frame: frame, feature: self)
        editor = e
        e.show()
    }

    // MARK: 出图以后

    func copy(_ image: CGImage) {
        let ns = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.writeObjects([ns])
        Toast.show("已复制截图")
    }

    /// 保存：弹出选位置的窗口，从设置里的默认文件夹开始。
    /// window 有就挂在它上面（编辑窗口），没有就单独弹（预览卡片、钉图）；saved 只在真的存好以后调
    func save(_ image: CGImage, in window: NSWindow? = nil, saved: (() -> Void)? = nil) {
        let dir = Paths.expand(config.screenshotSaveDir)
        Paths.ensure(dir)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = "Pounce \(f.string(from: Date())).png"
        panel.directoryURL = URL(fileURLWithPath: dir)
        panel.level = .floating + 1                 // 盖过预览卡片和钉图
        let done: (NSApplication.ModalResponse) -> Void = { r in
            guard r == .OK, let url = panel.url else { return }
            guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else { return }
            do {
                try data.write(to: url)
                Toast.show("已保存到 " + Paths.shorten(url.deletingLastPathComponent().path))
                saved?()
            } catch {
                Toast.show("保存失败：\(error.localizedDescription)")
            }
        }
        NSApp.activate(ignoringOtherApps: true)
        if let w = window { panel.beginSheetModal(for: w, completionHandler: done) } else { panel.begin(completionHandler: done) }
    }

    /// frame：图在屏幕上原来的位置（全局点坐标）
    func pin(_ image: CGImage, frame: NSRect) {
        let p = PinWindow(image: image, frame: frame) { [weak self] w in self?.pins.removeAll { $0 === w } }
        pins.append(p)
        p.show()
    }

    func recognize(_ image: CGImage, translate: Bool) {
        Task { @MainActor in
            let text: String
            do { text = try await OCR.recognize(image) } catch {
                Toast.show("识字失败：\(error.localizedDescription)")
                return
            }
            guard !text.isEmpty else { Toast.show("没识别到字"); return }
            if translate {
                Features.shared.translate.translate(text: text)
            } else {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(text, forType: .string)
                Toast.show("已复制 \(text.components(separatedBy: "\n").count) 行字")
            }
        }
    }
}

/// 冻住的一块屏幕
struct ScreenShot {
    let screen: NSScreen
    let image: CGImage
}

/// 用 ScreenCaptureKit 把每块屏幕截一张整图（不截鼠标）。
/// Pounce 自己的设置、剪贴板、钉图这些窗口照常截进去，截图不该让它们消失；只先收起一闪而过的小提示
enum Snapshot {
    static func captureAllScreens() async throws -> [ScreenShot] {
        await MainActor.run { Toast.hideNow(); HoverHint.hide() }      // 小提示先收起，免得冻进去
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        var out: [ScreenShot] = []
        for screen in NSScreen.screens {
            guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let display = content.displays.first(where: { $0.displayID == id.uint32Value }) else { continue }
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let cfg = SCStreamConfiguration()
            let scale = screen.backingScaleFactor
            cfg.width = Int(screen.frame.width * scale)
            cfg.height = Int(screen.frame.height * scale)
            cfg.showsCursor = false
            cfg.captureResolution = .best
            let img = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            out.append(ScreenShot(screen: screen, image: img))
        }
        return out
    }
}

/// 屏幕上的普通窗口（用来鼠标停在上面时自动框住），从前到后排，坐标是全局点（左下角原点）
enum WindowList {
    static func current() -> [CGRect] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return [] }
        let me = ProcessInfo.processInfo.processIdentifier
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        var out: [CGRect] = []
        for w in list {
            guard (w[kCGWindowLayer as String] as? Int) == 0,
                  (w[kCGWindowOwnerPID as String] as? Int32) != me,
                  ((w[kCGWindowAlpha as String] as? Double) ?? 1) > 0.05,
                  let b = w[kCGWindowBounds as String] as? NSDictionary,
                  let q = CGRect(dictionaryRepresentation: b), q.width > 40, q.height > 40 else { continue }
            // 系统给的是左上角原点（以主屏为准），换成 Cocoa 的左下角原点
            out.append(CGRect(x: q.minX, y: primaryH - q.maxY, width: q.width, height: q.height))
        }
        return out
    }
}

/// 屏幕下方的小提示，1.6 秒后消失
@MainActor
enum Toast {
    private static var panel: NSPanel?
    private static var hideWork: DispatchWorkItem?

    static func hideNow() {
        hideWork?.cancel()
        panel?.orderOut(nil)
    }

    static func show(_ text: String) {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 14, weight: .medium)
        label.textColor = .white
        label.sizeToFit()
        let size = NSSize(width: label.frame.width + 36, height: 38)
        let p = panel ?? {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.level = .statusBar
            p.isOpaque = false
            p.backgroundColor = .clear
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            return p
        }()
        panel = p
        let bg = NSView(frame: NSRect(origin: .zero, size: size))
        bg.wantsLayer = true
        bg.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.78).cgColor
        bg.layer?.cornerRadius = 10
        label.frame.origin = NSPoint(x: 18, y: (size.height - label.frame.height) / 2)
        bg.addSubview(label)
        p.contentView = bg
        let mouse = NSEvent.mouseLocation
        let vf = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame ?? .zero
        p.setFrame(NSRect(x: vf.midX - size.width / 2, y: vf.minY + 80, width: size.width, height: size.height), display: true)
        p.alphaValue = 1
        p.orderFrontRegardless()
        hideWork?.cancel()
        let w = DispatchWorkItem { panel?.orderOut(nil) }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: w)
    }
}
