import AppKit
import Quartz
import PounceCore

/// Quick Look 预览（⌘Y）。把自己挂进面板窗口的响应链，QLPreviewPanel 顺着链找到这里当控制者。
/// 预览期间 suppressHide = true，面板失焦不隐藏；关掉后恢复，焦点回到面板。
@MainActor
final class Previewer: NSResponder, @preconcurrency QLPreviewPanelDataSource, QLPreviewPanelDelegate {
    private var url: URL?
    private weak var runner: ActionRunner?
    private weak var host: NSWindow?

    override init() { super.init() }
    required init?(coder: NSCoder) { super.init(coder: coder) }

    func show(path: String, runner: ActionRunner) {
        guard let ql = QLPreviewPanel.shared() else { NSWorkspace.shared.open(URL(fileURLWithPath: path)); return }
        // 同一个文件再按一次 ⌘Y 就关
        if ql.isVisible, url?.path == path { close(); return }
        url = URL(fileURLWithPath: path)
        self.runner = runner
        runner.suppressHide = true
        let w = runner.panel.panel
        if w.nextResponder !== self {
            nextResponder = w.nextResponder
            w.nextResponder = self
            host = w
        }
        NSApp.activate(ignoringOtherApps: true)
        ql.updateController()
        if ql.isVisible { ql.reloadData() } else { ql.makeKeyAndOrderFront(nil) }
    }

    func close() {
        if QLPreviewPanel.sharedPreviewPanelExists(), let ql = QLPreviewPanel.shared(), ql.isVisible { ql.orderOut(nil) }
        finish()
    }

    private func finish() {
        url = nil
        if let w = host, w.nextResponder === self { w.nextResponder = nextResponder }
        host = nil
        guard let r = runner else { return }
        runner = nil
        r.suppressHide = false
        if r.panel.isVisible { r.panel.panel.makeKeyAndOrderFront(nil) }
    }

    // MARK: QLPreviewPanelController

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { url != nil }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.delegate = self
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        panel.delegate = nil
        finish()
    }

    // MARK: QLPreviewPanelDataSource

    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { url == nil ? 0 : 1 }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> QLPreviewItem! { url.map { $0 as NSURL } }
}
