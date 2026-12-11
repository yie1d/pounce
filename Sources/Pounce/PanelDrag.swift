import AppKit
import PounceCore

/// 结果拖出：有本地路径的项拖出文件 URL（拖进访达、聊天窗口、终端）。
extension PanelController {
    /// buildUI 里调一次：允许拖到别的 app。只给「拷贝」，不会把用户的文件移走。
    func installDrag() {
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.verticalMotionCanBeginDrag = true
    }

    @objc(tableView:pasteboardWriterForRow:)
    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard actionTarget == nil, row >= 0, row < items.count, let p = items[row].path,
              FileManager.default.fileExists(atPath: p) else { return nil }
        return URL(fileURLWithPath: p) as NSURL
    }
}
