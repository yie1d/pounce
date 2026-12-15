import Foundation

/// s / bd 网页搜索，以及直接打的网址。
public final class WebProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.web, .apps]
    public init() {}

    public static func url(_ e: WebEngine, _ text: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&+=?#")
        let q = text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        return e.template.replacingOccurrences(of: "{query}", with: q)
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        switch q.mode {
        case .web:
            guard let e = q.webEngine else { return [] }
            if q.text.isEmpty {
                return [Item(id: "web:" + e.prefix, kind: .message, title: "用\(e.name)搜：接着打要搜的字", icon: .symbol("globe"))]
            }
            return [Item(id: "web:" + e.prefix, kind: .webSearch, title: "用\(e.name)搜「\(q.text)」", subtitle: Self.url(e, q.text),
                         icon: .symbol("globe"), payload: .url(Self.url(e, q.text)), score: Ranker.exactBase * 4)]
        case .apps:
            guard let u = QueryParser.looksLikeURL(q.text) else { return [] }
            return [Item(id: "url:" + u, kind: .url, title: "打开 " + q.text, subtitle: u, icon: .symbol("safari"),
                         payload: .url(u), score: Ranker.exactBase * 4)]
        default: return []
        }
    }
}

/// > 命令：在 iTerm 当前窗口开 tab 执行。
public final class ShellProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.shell]
    private var terminal = "终端"
    public init() {}
    public func reload(config: Config) { terminal = AppRef.displayName(config.effectiveTerminal) }
    static func quote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        if let dir = q.shellDir {
            let name = (dir as NSString).lastPathComponent
            let cd = "cd " + Self.quote(dir)
            if q.text.isEmpty {
                return [Item(id: "shell:dir", kind: .shell, title: "在 \(terminal) 打开 \(name)", subtitle: "接着打命令，就在这个文件夹里执行 · " + Paths.shorten(dir),
                             icon: .symbol("terminal"), payload: .shell(cd), score: Ranker.exactBase * 4)]
            }
            return [Item(id: "shell:dir", kind: .shell, title: "在 \(name) 里执行 \(q.text)", subtitle: "⌘↩ 后台执行 · " + Paths.shorten(dir),
                         icon: .symbol("terminal"), payload: .shell(cd + " && " + q.text), score: Ranker.exactBase * 4)]
        }
        if q.text.isEmpty {
            return [Item(id: "shell", kind: .message, title: "在 \(terminal) 里执行：接着打命令", icon: .symbol("terminal"))]
        }
        return [Item(id: "shell", kind: .shell, title: q.text, subtitle: "↩ 在 \(terminal) 执行 · ⌘↩ 后台执行",
                     icon: .symbol("terminal"), payload: .shell(q.text), score: Ranker.exactBase * 4)]
    }
}

/// 内置命令：和 app 一起搜。
public final class CommandsProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.apps]

    struct Cmd { let id: String; let title: String; let subtitle: String; let symbol: String; let cand: Candidate }
    private let commands: [Cmd]

    public init() {
        let list: [(String, String, String, String, [String])] = [
            ("settings", "Pounce 设置", "打开设置窗口", "gearshape", ["pounce settings", "pounce preferences"]),
            ("reindex", "重建文件索引", "重新扫描文件", "arrow.clockwise", ["reindex", "rebuild index"]),
            ("clipboard.pause", "暂停 / 恢复剪贴板记录", "", "pause.circle", ["pause clipboard"]),
            ("clipboard.clear", "清空剪贴板历史", "要确认", "trash", ["clear clipboard"]),
            ("edit.config", "编辑 Pounce 配置文件", Paths.shorten(Paths.configFile), "square.and.pencil", ["pounce config"]),
            ("edit.entries", "编辑条目文件", Paths.shorten(Paths.entriesFile), "square.and.pencil", ["entries"]),
            ("quit", "退出 Pounce", "", "power", ["quit pounce", "exit pounce"]),
            ("system.lock", "锁屏", "", "lock", ["lock screen", "锁定屏幕"]),
            ("system.sleep", "睡眠", "", "moon", ["sleep"]),
            ("system.emptytrash", "清空废纸篓", "要确认", "trash.slash", ["empty trash"]),
        ]
        commands = list.map { Cmd(id: $0.0, title: $0.1, subtitle: $0.2, symbol: $0.3, cand: Candidate(names: [$0.1] + $0.4)) }
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        guard !q.terms.isEmpty else { return [] }
        return commands.compactMap { c in
            guard let s = Ranker.score(q.terms, c.cand) else { return nil }
            return Item(id: "cmd:" + c.id, kind: .command, title: c.title, subtitle: c.subtitle, icon: .symbol(c.symbol),
                        payload: .command(c.id), highlights: s.nameIndex == 0 ? s.highlights : [], score: s.score)
        }
    }
}

/// 路径浏览：/ ~/ file:// 开头。列出目录内容（含隐藏项），用最后一段筛。
public final class BrowseProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.browse]
    private let lock = NSLock()
    private var groups: [String: [String]] = Config().types
    public init() {}
    public func reload(config: Config) { lock.lock(); groups = config.types; lock.unlock() }

    /// ~/x/ :dir 这类过滤：:dir 只要文件夹，:img 等按扩展名
    func passes(_ path: String, types: [String], groups: [String: [String]]) -> Bool {
        guard !types.isEmpty else { return true }
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        let ext = (path as NSString).pathExtension.lowercased()
        for t in types {
            let n = t.hasPrefix(":") ? String(t.dropFirst()) : t
            if t.hasPrefix(":") && n == "dir" { if isDir.boolValue && ext != "app" { return true }; continue }
            let list = t.hasPrefix(":") ? (groups[n] ?? []) : [n]
            if !isDir.boolValue && list.contains(ext) { return true }
        }
        return false
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        var t = q.text
        if t.lowercased().hasPrefix("file://") { t = URL(string: t)?.path ?? String(t.dropFirst(7)) }
        t = t.removingPercentEncoding ?? t
        let expanded = Paths.expand(t)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        var out: [Item] = []
        // 整个路径就是一个存在的文件 / 目录：第一项是它本身
        let lastComp = (t as NSString).lastPathComponent
        if fm.fileExists(atPath: expanded, isDirectory: &isDir), !t.hasSuffix("/"), lastComp != ".", lastComp != ".." {
            out.append(Self.item(path: expanded, score: Ranker.exactBase * 4))
            if !isDir.boolValue { return out }
        }
        let dir: String, filter: String
        if t.hasSuffix("/") {
            dir = expanded; filter = ""
        } else {
            dir = (expanded as NSString).deletingLastPathComponent
            filter = (expanded as NSString).lastPathComponent
        }
        lock.lock(); let g = groups; lock.unlock()
        if !q.types.isEmpty { out = out.filter { passes($0.path ?? "", types: q.types, groups: g) } }
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return out }
        var scored: [Item] = []
        for n in names where n != ".DS_Store" {
            if cancel.isCancelled { return [] }
            let p = (dir as NSString).appendingPathComponent(n)
            if p == expanded { continue }
            if !q.types.isEmpty && !passes(p, types: q.types, groups: g) { continue }
            if filter.isEmpty {
                scored.append(Self.item(path: p, score: n.hasPrefix(".") ? -1 : 0))
            } else if let r = Matcher.match(filter, n) {
                var it = Self.item(path: p, score: (r.isPrefix ? Ranker.prefixBase : Ranker.nameBase) + r.score)
                it.highlights = r.positions
                scored.append(it)
            }
        }
        if filter.isEmpty { scored.sort { ($0.score, $1.title.lowercased()) > ($1.score, $0.title.lowercased()) } }
        return out + scored
    }

    public static func item(path: String, score: Int) -> Item {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: path, isDirectory: &isDir)
        let name = (path as NSString).lastPathComponent
        let isApp = path.hasSuffix(".app")
        let kind: ItemKind = isApp ? .app : (isDir.boolValue ? .folder : .file)
        return Item(id: (kind == .app ? "app:" : "file:") + path, kind: kind, title: name,
                    subtitle: Paths.shorten((path as NSString).deletingLastPathComponent), icon: .file(path),
                    payload: .path(path), score: score, accessory: isDir.boolValue && !isApp ? "›" : "")
    }
}
