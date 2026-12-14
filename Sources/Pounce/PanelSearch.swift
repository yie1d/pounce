import AppKit
import PounceCore

/// 搜索调度：每次按键一个版本号，旧查询取消；结果回来时版本号对得上才显示。
extension PanelController: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        historyIndex = nil
        if actionTarget != nil { filterActions(); return }
        // 输入法正在组字时不搜，组完再搜
        if field.hasMarkedText { return }
        runSearch()
    }

    func runSearch() {
        generation += 1
        let gen = generation
        cancel.cancel()
        let token = CancelToken()
        cancel = token
        let q = parseCurrent()
        let engine = self.engine
        searchQueue.async {
            let result = engine.search(q, limit: 60, cancel: token)
            // fd myapp/：同名文件夹有好几个时，底栏说一声
            var note: String?
            if q.mode == .files, !q.scopes.isEmpty, let fp = engine.provider(FilesProvider.self) {
                let parts = zip(q.scopes, fp.scopeCounts(q.scopes, direct: q.directScopes)).filter { $0.1 > 1 }.map { "\($0.1) 个 \(($0.0.dropLast() as NSString).lastPathComponent)" }
                if !parts.isEmpty { note = "在 " + parts.joined(separator: "、") + " 里搜" }
            }
            if token.isCancelled { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    self.scopeNote = note
                    self.apply(result, query: q)
                }
            }
        }
    }

    func apply(_ result: [Item], query: Query) {
        // 用户移动过选中项：新结果来了按 id 保持
        var keepID = (lastQuery?.raw == query.raw) ? selectedItem?.id : nil
        if let p = pendingSelectID { keepID = p; pendingSelectID = nil }
        items = result
        lastQuery = query
        if actionTarget == nil { table.reloadData() }
        if let keepID, let idx = items.firstIndex(where: { $0.id == keepID }) { select(idx) } else { select(0) }
        if items.isEmpty { if messageTimer == nil { footer.stringValue = "" } }
        resize()
        if let k = pendingEnter {
            pendingEnter = nil
            performNow(k)
        }
    }

    /// 改输入框内容并重新搜（导航用）
    func setQuery(_ text: String) {
        recordNav()
        exitActions(restore: false)
        if !scopePins.isEmpty { scopePins = []; updateModeTag() }
        field.stringValue = text
        if let ed = field.currentEditor() { ed.selectedRange = NSRange(location: (text as NSString).length, length: 0) }
        clearTypingUndo()
        runSearch()
    }
}
