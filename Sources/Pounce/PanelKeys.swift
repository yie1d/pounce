import AppKit
import Carbon
import PounceCore

/// 面板里的按键。一个键在哪都是同一个意思（见设计文档 §7.3）。
extension PanelController {
    func installKeyMonitor() {
        guard keyMonitor == nil else { return }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            MainActor.assumeIsolated {
                guard let self, e.window === self.panel else { return e }
                return self.handle(e) ? nil : e
            }
        }
    }

    func removeKeyMonitor() {
        if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    }

    /// 返回 true 表示吃掉这个键
    func handle(_ e: NSEvent) -> Bool {
        // 输入法组字时，所有键交给输入法
        if field.hasMarkedText { return false }
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let code = Int(e.keyCode)
        let editor = field.currentEditor() as? NSTextView
        let hasSelection = (editor?.selectedRange().length ?? 0) > 0
        let cursorAtEnd = (editor?.selectedRange().location ?? 0) == (field.stringValue as NSString).length && !hasSelection

        switch (code, mods) {
        case (kVK_DownArrow, []), (kVK_ANSI_N, [.control]):
            move(1); return true
        case (kVK_UpArrow, []), (kVK_ANSI_P, [.control]):
            if selectedRow <= 0, actionTarget == nil { recallHistory(); return true }
            move(-1); return true
        case (kVK_Return, []), (kVK_ANSI_KeypadEnter, []):
            perform(.primary); return true
        case (kVK_Return, [.command]):
            onItem(.reveal); return true
        case (kVK_Return, [.option]):
            onItem(.iterm); return true
        case (kVK_Return, [.control]):
            webSearchCurrent(); return true
        case (kVK_ANSI_O, [.command]):
            if actionTarget != nil { exitActions(restore: true) } else { openActions() }
            return true
        case (kVK_ANSI_C, [.command]):
            if hasSelection { editor?.copy(nil); return true }   // 输入框里选了字：复制那几个字
            onItem(.copy); return true
        case (kVK_ANSI_C, [.command, .option]):
            onItem(.copyName); return true
        case (kVK_UpArrow, [.command]):
            if actionTarget != nil { backToTarget() }
            goParent(); return true
        case (kVK_RightArrow, []):
            guard cursorAtEnd, actionTarget == nil, let it = selectedItem, Actions.title(.enter, for: it) != nil else { return false }
            perform(.enter); return true
        case (kVK_ANSI_Y, [.command]):
            onItem(.preview); return true
        case (kVK_Delete, [.command]):
            if let it = actionTarget ?? selectedItem, Actions.title(.delete, for: it) != nil { onItem(.delete); return true }
            return false                          // 否则交给输入框（删到行首）
        case (kVK_Delete, []):
            if field.stringValue.isEmpty, subActions != nil {   // 打开方式 -> 回到操作列表
                subActions = nil; filterActions(); updateModeTag(); return true
            }
            if field.stringValue.isEmpty, !scopePins.isEmpty, actionTarget == nil { popPin(); return true }
            if field.stringValue.isEmpty, forcedMode != nil, actionTarget == nil {
                forcedMode = nil; updateModeTag(); runSearch(); return true
            }
            return false
        case (kVK_ANSI_Z, [.command]):
            // 先撤跳转后打的字，再退回上一次跳转前，最后撤销移到废纸篓
            if editor?.undoManager?.canUndo ?? false { editor?.undoManager?.undo() }
            else if !undoNav() { runner.undo() }
            return true
        case (kVK_ANSI_Z, [.command, .shift]):
            editor?.undoManager?.redo(); return true
        // 菜单栏 app 没有主菜单，输入框的编辑快捷键要自己接（照剪贴板窗口）
        case (kVK_ANSI_A, [.command]): editor?.selectAll(nil); return true
        case (kVK_ANSI_V, [.command]): editor?.paste(nil); return true
        case (kVK_ANSI_X, [.command]): editor?.cut(nil); return true
        case (kVK_ANSI_A, [.command, .option]):
            if actionTarget != nil { backToTarget() }
            if let it = selectedItem { runner.setAlias(it) }; return true
        case (kVK_Tab, []):
            complete(); return true
        case (kVK_Escape, _):
            escape(); return true
        case (kVK_ANSI_Comma, [.command]):
            hide(); runner.showSettings(); return true
        case (kVK_ANSI_Period, [.command, .shift]):
            runner.toggleHidden(); return true
        default:
            // ⌘1 ~ ⌘9
            if mods == [.command], let ch = e.charactersIgnoringModifiers, let n = Int(ch), (1...9).contains(n) {
                let row = n - 1
                if row < (actionTarget != nil ? actionList.count : items.count) { select(row); perform(.primary) }
                return true
            }
            return false
        }
    }

    /// 操作列表里也能直接按快捷键：先回到结果列表、选回那一项，再执行
    func onItem(_ kind: ActionKind) {
        if actionTarget != nil { backToTarget() }
        perform(kind)
    }

    func backToTarget() {
        guard actionTarget != nil else { return }
        exitActions(restore: true)
    }

    func move(_ d: Int) {
        let count = actionTarget != nil ? actionList.count : items.count
        guard count > 0 else { return }
        var r = selectedRow + d
        if r < 0 { r = count - 1 } else if r >= count { r = 0 }
        select(r)
    }

    func recallHistory() {
        guard !history.isEmpty else { return }
        let i = (historyIndex ?? history.count) - 1
        guard i >= 0 else { return }
        historyIndex = i
        setQuery(history[i])
        historyIndex = i
    }

    func escape() {
        if actionTarget != nil { exitActions(restore: true); return }
        if !field.stringValue.isEmpty {
            if scopePins.isEmpty { setQuery("") } else { field.stringValue = ""; runSearch() }
            return
        }
        if !scopePins.isEmpty { scopePins = []; field.stringValue = config.filesPrefix + " "; updateModeTag(); runSearch(); return }
        if forcedMode != nil, forcedMode != .clipboard { forcedMode = nil; updateModeTag(); runSearch(); return }
        hide()
    }

    /// Tab：把选中项的名字或路径填进输入框
    func complete() {
        guard actionTarget == nil, let it = selectedItem else { return }
        if it.kind == .typeHint, case .command(let w) = it.payload { applyTypeHint(w); return }
        let q = lastQuery ?? parseCurrent()
        switch it.kind {
        case .folder, .repo:
            // fd 里变成文件夹标签，接着打 automation/ .py 就只在它下面搜；别处照旧进文件夹看
            if let p = it.path { if q.mode == .files { pushPin(p) } else { setQuery(Paths.shorten(p) + "/") } }
        case .file:
            // 填全名，不填路径
            if q.mode == .files, !scopePins.isEmpty { field.stringValue = it.title; runSearch() }
            else if q.mode == .files { setQuery(config.filesPrefix + " " + it.title) }
            else if let p = it.path { setQuery(Paths.shorten(p)) }
        case .app:
            if let p = it.path { setQuery(Paths.shorten(p)) }
        case .entryGroup:
            if case .entryGroup(let path) = it.payload { setQuery(config.entriesPrefix + " " + path.joined(separator: "/") + "/") }
        case .entry:
            if case .entry(let path, _, _) = it.payload { setQuery(config.entriesPrefix + " " + path.joined(separator: "/")) }
        default:
            let prefix = String(q.raw.prefix(q.prefixLength))
            setQuery(prefix + it.title)
        }
    }

    /// ⌘↑：进所在文件夹 / 条目上一层；已经在浏览目录时再往上
    func goParent() {
        let q = lastQuery ?? parseCurrent()
        if q.mode == .browse {
            var p = Paths.expand(q.text)
            if p.hasSuffix("/") { p.removeLast() }
            let parent = (p as NSString).deletingLastPathComponent
            guard !parent.isEmpty else { return }
            setQuery(Paths.shorten(parent) + (parent == "/" ? "" : "/"))
            return
        }
        if q.mode == .entries, let first = q.terms.first, first.hasSuffix("/"), selectedItem == nil || q.terms.count == 1 {
            let segs = first.split(separator: "/").dropLast()
            setQuery(config.entriesPrefix + " " + (segs.isEmpty ? "" : segs.joined(separator: "/") + "/"))
            return
        }
        guard let it = selectedItem else { return }
        switch it.kind {
        case .app, .file, .folder, .repo:
            if let p = it.path {
                let parent = (p as NSString).deletingLastPathComponent
                setQuery(Paths.shorten(parent) + "/")
            }
        case .entry, .entryGroup:
            var path: [String] = []
            if case .entry(let p, _, _) = it.payload { path = p }
            if case .entryGroup(let p) = it.payload { path = p }
            let up = path.dropLast()
            setQuery(config.entriesPrefix + " " + (up.isEmpty ? "" : up.joined(separator: "/") + "/"))
        default: break
        }
    }

    /// ⌃↩：用第一个网页引擎搜当前输入
    func webSearchCurrent() {
        let q = lastQuery ?? parseCurrent()
        let text = q.text.isEmpty ? field.stringValue : q.text
        guard !text.isEmpty, let e = config.web.first(where: { config.fallbacks.contains($0.prefix) }) ?? config.web.first else { return }
        hide()
        if let u = URL(string: WebProvider.url(e, text)) { NSWorkspace.shared.open(u) }
    }
}
