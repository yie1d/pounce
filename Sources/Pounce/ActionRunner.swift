import AppKit
import PounceCore

/// 执行动作。剪贴板、翻译、预览、设置各自的功能通过 Features 接进来。
@MainActor
final class ActionRunner {
    unowned let panel: PanelController
    /// Quick Look、确认框期间为 true，面板失焦也不隐藏
    var suppressHide = false

    init(panel: PanelController) { self.panel = panel }

    var engine: Engine { panel.engine }
    var config: Config { engine.config }
    var features: Features { Features.shared }

    func actions(for item: Item) -> [ActionSpec] {
        Actions.all(for: item, config: config)
    }

    func panelDidHide() { features.preview.close() }

    func run(_ spec: ActionSpec, on item: Item, query: Query?) {
        if let q = query, [.primary, .reveal, .iterm, .copy].contains(spec.kind) {
            engine.record(item, query: q)
            // 用过的扩展名记下来，打 . 时提示
            if q.mode == .files || q.mode == .browse, item.kind != .typeHint {
                engine.provider(TypeHintProvider.self)?.noteExtensions(q.types.filter { !$0.hasPrefix(":") })
            }
        }
        // 类型提示：补进输入框
        if item.kind == .typeHint, case .command(let w) = item.payload { panel.applyTypeHint(w); return }
        // 剪贴板条目交给剪贴板功能
        if item.kind == .clipboard {
            if features.clipboard.run(spec, on: item, panel: panel) { return }
        }
        switch spec.kind {
        case .primary: primary(item)
        case .reveal:
            if case .process(_, _, let pp) = item.payload, !pp.isEmpty {
                panel.hide()
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: ProcessProvider.appBundle(pp) ?? pp)])
                return
            }
            guard let p = item.path else { return }
            panel.hide()
            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: p)])
        case .iterm: iterm(item)
        case .copy: copy(item)
        case .copyName:
            Paster.copy(item.title, secret: false)
            panel.hide()
        case .parent: panel.goParent()
        case .enter: enter(item)
        case .preview:
            if let p = item.path { features.preview.show(path: p, runner: self) }
        case .delete:
            if case .process(let pid, let name, _) = item.payload { terminate(pid, name: name, force: false); return }
            trash(item)
        case .openWithMenu:
            guard let p = item.path else { return }
            let specs = Self.openWithSpecs(for: p)
            if specs.isEmpty { panel.flash("没有能打开它的 app"); return }
            panel.showSubActions(specs)
        case .openWith:
            guard let p = item.path, let app = spec.argument else { return }
            panel.hide()
            openWith(p, app: app)
        case .quit, .forceQuit:
            if case .process(let pid, let name, _) = item.payload { terminate(pid, name: name, force: spec.kind == .forceQuit); return }
            guard let p = item.path else { return }
            let apps = NSWorkspace.shared.runningApplications.filter { $0.bundleURL?.path == p }
            if apps.isEmpty { panel.flash("没在运行"); return }
            for a in apps { _ = spec.kind == .quit ? a.terminate() : a.forceTerminate() }
            panel.hide()
        case .searchHere:
            guard let p = item.path else { return }
            panel.recordNav()
            panel.scopePins = []
            panel.pushPin(p, record: false)
        case .excludeFromIndex:
            guard let p = item.path else { return }
            features.files.exclude(path: p)
            panel.flash("已从索引排除 " + Paths.shorten(p))
        case .showValue:
            guard case .entry(_, let v, _) = item.payload else { return }
            confirm("显示「\(item.title)」的原文？", ok: "显示") { [weak self] in self?.alert(item.title, v) }
        case .setAlias: setAlias(item)
        case .resetRank:
            engine.learner.reset(id: item.id)
            panel.flash("已重置排名")
            panel.runSearch()
        case .newWindowShell:
            if case .shell(let cmd) = item.payload { panel.hide(); runShell(cmd, alternate: true) }
        case .translate, .pastePlain, .openLinks, .copyLinks, .saveAsEntry:
            break   // 只有剪贴板条目有，上面已经交出去
        }
    }

    // MARK: ↩

    func primary(_ item: Item) {
        switch item.payload {
        case .path(let p):
            panel.hide()
            NSWorkspace.shared.open(URL(fileURLWithPath: p))
        case .url(let u):
            panel.hide()
            if let url = URL(string: u) { NSWorkspace.shared.open(url) }
        case .entry(_, let v, let act):
            switch act {
            case .paste:
                panel.hide()
                if !Paster.paste(v, secret: true, restore: true) { askAccessibility() }
            case .copy:
                Paster.copy(v, secret: true)
                panel.hide()
            case .open:
                panel.hide()
                if v.hasPrefix("/") || v.hasPrefix("~") { NSWorkspace.shared.open(URL(fileURLWithPath: Paths.expand(v))) }
                else if let u = URL(string: QueryParser.looksLikeURL(v) ?? v) { NSWorkspace.shared.open(u) }
            case .run:
                panel.hide()
                runShell(v, alternate: false)
            case .exec:
                panel.hide()
                execInBackground(v, title: item.title)
            }
        case .entryGroup: enter(item)
        case .shell(let cmd):
            panel.hide()
            runShell(cmd, alternate: false)
        case .command(let c): command(c, item: item)
        case .route(_, let q): panel.setQuery(q)
        case .calc(let v):
            Paster.copy(v, secret: false)
            panel.hide()
        case .process(let pid, let name, _): terminate(pid, name: name, force: false)
        case .clipboard: break
        case .none: break
        }
    }

    /// 结束进程：先 SIGTERM，1 秒后还在就提示用强制结束
    func terminate(_ pid: Int32, name: String, force: Bool) {
        if kill(pid, force ? SIGKILL : SIGTERM) != 0 {
            panel.flash(errno == EPERM ? "没有权限结束「\(name)」：系统或别的用户的进程" : "「\(name)」已经不在了")
            panel.runSearch()
            return
        }
        panel.flash(force ? "已强制结束「\(name)」" : "已让「\(name)」退出…")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                if kill(pid, 0) == 0 { self.panel.flash("「\(name)」还没退出，⌘O 里选「强制结束」") }
                else if !force { self.panel.flash("已结束「\(name)」") }
                if self.panel.isVisible { self.panel.runSearch() }
            }
        }
    }

    func enter(_ item: Item) {
        switch item.kind {
        case .folder, .repo:
            if let p = item.path { panel.setQuery(Paths.shorten(p) + "/") }
        case .entryGroup:
            if case .entryGroup(let path) = item.payload { panel.setQuery(config.entriesPrefix + " " + path.joined(separator: "/") + "/") }
        default: break
        }
    }

    func copy(_ item: Item) {
        switch item.payload {
        case .path(let p): Paster.copy(p, secret: false)
        case .url(let u): Paster.copy(u, secret: false)
        case .entry(_, let v, let act): Paster.copy(v, secret: act == .paste || act == .copy)
        case .shell(let c): Paster.copy(c, secret: false)
        case .calc(let v): Paster.copy(v, secret: false)
        case .process(let pid, _, _): Paster.copy(String(pid), secret: false)
        default: return
        }
        panel.hide()
    }

    func iterm(_ item: Item) {
        if case .shell(let cmd) = item.payload { panel.hide(); runShell(cmd, alternate: true); return }
        if case .entry(_, let cmd, .exec) = item.payload { panel.hide(); runShell(cmd, alternate: false); return }   // 想看输出时在终端跑
        guard var p = item.path else { return }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: p, isDirectory: &isDir)
        if !isDir.boolValue { p = (p as NSString).deletingLastPathComponent }
        panel.hide()
        runShell("cd " + Terminal.shellQuote(p), alternate: false)
    }

    /// _do: exec：用登录 shell 在后台跑，不开终端。输出不显示也不存；出错或超时发系统通知
    func execInBackground(_ cmd: String, title: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/zsh")
            p.arguments = ["-lc", cmd]
            p.standardInput = FileHandle.nullDevice
            p.standardOutput = FileHandle.nullDevice
            let errPipe = Pipe()
            p.standardError = errPipe
            var problem: String?
            do {
                try p.run()
                // 先读完 stderr 再等，免得输出太多把管道塞满卡住
                var errData = Data()
                let reader = DispatchQueue(label: "pounce.exec.stderr")
                reader.async { errData = errPipe.fileHandleForReading.readDataToEndOfFile() }
                let deadline = Date().addingTimeInterval(10)
                while p.isRunning && Date() < deadline { usleep(20_000) }
                if p.isRunning {
                    p.terminate()
                    problem = "超过 10 秒没跑完，已停止"
                } else {
                    reader.sync {}
                    if p.terminationStatus != 0 {
                        let e = String(decoding: errData, as: UTF8.self).split(separator: "\n").prefix(3).joined(separator: "\n")
                        problem = "出错（退出码 \(p.terminationStatus)）" + (e.isEmpty ? "" : "：" + e)
                    }
                }
            } catch { problem = "启动失败：\(error.localizedDescription)" }
            DispatchQueue.main.async {
                if let problem { Features.shared.notify("「\(title)」" + problem) }
                else { Features.shared.notify("「\(title)」已执行") }
            }
        }
    }

    /// alternate：⌥↩，用另一种方式（默认是新窗口时开新标签页，其他时候开新窗口）
    func runShell(_ cmd: String, alternate: Bool) {
        let app = Self.findApp(config.effectiveTerminal) ?? URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")
        let name = AppRef.displayName(app.path)
        let base: Terminal.Mode = config.shellReuse ? .reuse : (config.shellNewTab ? .tab : .window)
        let mode: Terminal.Mode = alternate ? (base == .window ? .tab : .window) : base
        Terminal.run(cmd, app: app, mode: mode) { err in
            guard let err else { return }
            NSLog("Pounce: %@ 执行失败：%@", name, err)
            // 没有自动化权限、不认识的终端：退化成打开终端，并把命令放进剪贴板
            Paster.copy(cmd, secret: false)
            NSWorkspace.shared.open(app)
            Features.shared.notify(err == Terminal.unsupported
                ? "\(name) 不能自动执行，命令已复制，粘贴进去执行。"
                : "没能控制 \(name)，命令已复制，粘贴进去执行。请在 系统设置 → 隐私与安全性 → 自动化 里允许 Pounce 控制 \(name)。")
        }
    }

    func openWith(_ path: String, app: String) {
        let ws = NSWorkspace.shared
        guard let appURL = Self.findApp(app) else { panel.flash("找不到 \(AppRef.displayName(app))"); return }
        ws.open([URL(fileURLWithPath: path)], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration())
    }

    /// 系统认为能打开这个文件或文件夹的 app，默认的排第一（照访达「打开方式」）
    static func openWithSpecs(for path: String) -> [ActionSpec] {
        let ws = NSWorkspace.shared
        let url = URL(fileURLWithPath: path)
        let def = ws.urlForApplication(toOpen: url)
        var seen = Set<String>(), out: [ActionSpec] = []
        let others = ws.urlsForApplications(toOpen: url).sorted {
            FileManager.default.displayName(atPath: $0.path).localizedStandardCompare(FileManager.default.displayName(atPath: $1.path)) == .orderedAscending
        }
        for u in (def.map { [$0] } ?? []) + others where !u.path.contains("/.") {   // 跳过 .xxx.app.installing 这类临时 app
            let key = Bundle(url: u)?.bundleIdentifier ?? u.path
            guard seen.insert(key).inserted else { continue }
            var name = FileManager.default.displayName(atPath: u.path)
            if name.hasSuffix(".app") { name.removeLast(4) }
            out.append(ActionSpec(.openWith, u == def ? "\(name)（默认）" : name, argument: u.path))
        }
        return out
    }

    /// 配置里的 app（路径 / bundle id / 旧写法的 app 名）→ app 的位置；找不到返回 nil
    static func findApp(_ ref: String) -> URL? {
        let fm = FileManager.default
        if AppRef.isPath(ref) {
            let p = Paths.expand(ref)
            return fm.fileExists(atPath: p) ? URL(fileURLWithPath: p) : nil
        }
        if AppRef.isBundleID(ref), let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: ref) { return u }
        let name = ref
        for d in ["/Applications", Paths.home + "/Applications", "/System/Applications", "/System/Applications/Utilities"] {
            let p = d + "/" + name + ".app"
            if fm.fileExists(atPath: p) { return URL(fileURLWithPath: p) }
        }
        return nil
    }

    func trash(_ item: Item) {
        guard let p = item.path else { return }
        do {
            var out: NSURL?
            try FileManager.default.trashItem(at: URL(fileURLWithPath: p), resultingItemURL: &out)
            if let out = out as URL? { lastTrashed = (URL(fileURLWithPath: p), out) }
            panel.flash("已移到废纸篓 · ⌘Z 撤销")
            panel.runSearch()
        } catch {
            panel.flash("移到废纸篓失败：\(error.localizedDescription)")
        }
    }

    var lastTrashed: (from: URL, to: URL)?

    func undo() {
        if let t = lastTrashed {
            do {
                try FileManager.default.moveItem(at: t.to, to: t.from)
                lastTrashed = nil
                panel.flash("已恢复 " + Paths.shorten(t.from.path))
                panel.runSearch()
            } catch { panel.flash("恢复失败：\(error.localizedDescription)") }
            return
        }
        features.clipboard.undoDelete(panel: panel)
    }

    // MARK: 内置命令

    func command(_ c: String, item: Item) {
        if c.hasPrefix("entries.add\t") {
            let parts = c.split(separator: "\t", maxSplits: 2).map(String.init)
            guard parts.count == 3 else { return }
            addEntry(path: parts[1].split(separator: "/").map(String.init), value: parts[2])
            return
        }
        switch c {
        case "settings": panel.hide(); showSettings()
        case "reindex": features.files.reindex(); panel.flash("开始重建文件索引")
        case "clipboard.pause": panel.flash(features.clipboard.togglePause() ? "剪贴板记录已暂停" : "剪贴板记录已恢复")
        case "clipboard.clear":
            confirm("清空全部剪贴板历史？", ok: "清空") { [weak self] in
                self?.features.clipboard.clearAll()
                self?.panel.flash("已清空")
            }
        case "edit.config": panel.hide(); editFile(Paths.configFile, template: Features.configTemplate)
        case "edit.entries", "entries.edit":
            panel.hide()
            editFile(engine.provider(EntriesProvider.self)?.filePath ?? Paths.entriesFile, template: Features.entriesTemplate)
        case "quit": NSApp.terminate(nil)
        case "system.lock":
            panel.hide()
            // ⌃⌘Q 锁屏
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                let src = CGEventSource(stateID: .privateState)
                let d = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: true)
                let u = CGEvent(keyboardEventSource: src, virtualKey: 12, keyDown: false)
                d?.flags = [.maskCommand, .maskControl]; u?.flags = [.maskCommand, .maskControl]
                d?.post(tap: .cghidEventTap); u?.post(tap: .cghidEventTap)
            }
        case "system.sleep":
            panel.hide()
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset"); p.arguments = ["sleepnow"]; try? p.run()
        case "system.emptytrash":
            confirm("清空废纸篓？这一步不能撤销。", ok: "清空") {
                let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                p.arguments = ["-e", "tell application \"Finder\" to empty trash"]
                try? p.run()
            }
        default: break
        }
    }

    func addEntry(path: [String], value: String) {
        guard let ep = engine.provider(EntriesProvider.self) else { return }
        let doIt = { [weak self] in
            guard let self else { return }
            switch ep.add(path: path, value: value) {
            case .added: self.panel.flash("已加上 " + path.joined(separator: " › ")); self.panel.setQuery(self.config.entriesPrefix + " " + path.joined(separator: "/"))
            case .replaced: self.panel.flash("已覆盖 " + path.joined(separator: " › ")); self.panel.setQuery(self.config.entriesPrefix + " " + path.joined(separator: "/"))
            case .isGroup: self.panel.flash("「\(path.joined(separator: " › "))」是一层，不能直接写值")
            case .invalidPath: self.panel.flash("路径里不能有空格，也不能用 _ 开头")
            case .failed(let m): self.panel.flash("写入失败：" + m)
            }
        }
        if let n = ep.node(at: path), n.isLeaf { confirm("「\(path.joined(separator: " › "))」已经有了，要覆盖吗？", ok: "覆盖", doIt) }
        else { doIt() }
    }

    func editFile(_ path: String, template: String) {
        let fm = FileManager.default
        if !fm.fileExists(atPath: path) {
            Paths.ensure((path as NSString).deletingLastPathComponent)
            fm.createFile(atPath: path, contents: template.data(using: .utf8), attributes: [.posixPermissions: 0o600])
        }
        // 用系统默认应用打开；.jsonc 没有默认应用时用系统的文本编辑
        let url = URL(fileURLWithPath: path)
        if NSWorkspace.shared.urlForApplication(toOpen: url) != nil {
            NSWorkspace.shared.open(url)
        } else if let te = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.TextEdit") {
            NSWorkspace.shared.open([url], withApplicationAt: te, configuration: NSWorkspace.OpenConfiguration())
        }
    }

    func showSettings() { features.settings.show() }

    func toggleHidden() { panel.flash("隐藏文件开关在 fd 模式里生效") }

    func setAlias(_ item: Item) {
        suppressHide = true
        let a = NSAlert()
        a.messageText = "给「\(item.title)」起别名"
        a.informativeText = "以后直接打这个别名就是它"
        let tf = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        a.accessoryView = tf
        a.addButton(withTitle: "确定"); a.addButton(withTitle: "取消")
        a.window.initialFirstResponder = tf
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        suppressHide = false
        let name = tf.stringValue.trimmingCharacters(in: .whitespaces)
        guard r == .alertFirstButtonReturn, !name.isEmpty, !name.contains(" ") else { return }
        features.settings.setAlias(name, for: item.id)
        panel.flash("已设别名 \(name)")
    }

    // MARK: 小工具

    func askAccessibility() {
        _ = Paster.isTrusted(prompt: true)
        features.notify("已复制。直接粘贴需要「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能 → 打开 Pounce")
    }

    func confirm(_ text: String, ok: String, _ then: @escaping () -> Void) {
        suppressHide = true
        let a = NSAlert()
        a.messageText = text
        a.addButton(withTitle: ok); a.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        let r = a.runModal()
        suppressHide = false
        if r == .alertFirstButtonReturn { then() }
        panel.panel.makeKeyAndOrderFront(nil)
    }

    func alert(_ title: String, _ text: String) {
        suppressHide = true
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
        suppressHide = false
    }
}
