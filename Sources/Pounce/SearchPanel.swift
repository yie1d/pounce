import AppKit
import PounceCore

/// 不抢焦点的浮动面板：弹出时上一个 app 还在前台，粘贴不用切回去。
final class SearchPanel: NSPanel {
    var onResignKey: (() -> Void)?

    init() {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 680, height: 60),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isMovableByWindowBackground = true   // 按住空白处、底栏能拖着走
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .none
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
}

/// 输入框：只为了拿到输入法组字状态
final class SearchField: NSTextField {
    var hasMarkedText: Bool { (currentEditor() as? NSTextView)?.hasMarkedText() ?? false }
}

/// 结果表：右键、两指点都打开操作列表
final class ResultTable: NSTableView {
    var onContextClick: ((Int) -> Void)?
    var onDoubleClick: ((Int) -> Void)?
    override func menu(for event: NSEvent) -> NSMenu? {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { onContextClick?(row) }
        return nil
    }
    override func mouseDown(with event: NSEvent) {
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if event.clickCount == 2, row >= 0 { onDoubleClick?(row); return }
        super.mouseDown(with: event)
    }
}

/// 按住它能拖动窗口的文字（面板底栏）
final class DragLabel: NSTextField {
    override var mouseDownCanMoveWindow: Bool { true }
}
