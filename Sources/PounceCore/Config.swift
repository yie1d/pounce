import Foundation

/// 所有路径集中在这里，不在别处手拼。
public enum Paths {
    public static let home = NSHomeDirectory()
    public static var configDir: String { env("POUNCE_CONFIG_DIR") ?? home + "/.config/pounce" }
    public static var configFile: String { configDir + "/config.jsonc" }
    public static var entriesFile: String { configDir + "/entries.jsonc" }
    public static var dataDir: String { env("POUNCE_DATA_DIR") ?? home + "/Library/Application Support/com.yie1d.pounce" }
    public static var logDir: String { home + "/Library/Logs/com.yie1d.pounce" }

    public static func expand(_ p: String) -> String { (p as NSString).expandingTildeInPath }
    public static func shorten(_ p: String) -> String {
        if p == home { return "~" }
        if p.hasPrefix(home + "/") { return "~" + p.dropFirst(home.count) }
        return p
    }
    public static func ensure(_ dir: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    private static func env(_ k: String) -> String? {
        guard let v = ProcessInfo.processInfo.environment[k], !v.isEmpty else { return nil }
        return v
    }
}

/// 没搜到 app 时底下给的一项：名字（显示用）+ 命令（和在面板里打的一样，{q} 换成打的字）
public struct Fallback: Sendable, Equatable {
    public var name: String
    public var run: String
    public init(name: String, run: String) { self.name = name; self.run = run }

    /// 把打的字填进命令：有 {q} 就替换，没有就接在后面
    public func command(_ q: String) -> String {
        run.contains("{q}") ? run.replacingOccurrences(of: "{q}", with: q) : run.trimmingCharacters(in: .whitespaces) + " " + q
    }

    /// 这一项哪里不对（设置页小窗用），没问题返回 nil
    public var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "写个名字" }
        if run.trimmingCharacters(in: .whitespaces).isEmpty { return "写条命令，比如 fd {q}" }
        return nil
    }
}

public struct WebEngine: Sendable, Equatable {
    public var prefix: String
    public var name: String
    public var template: String   // 含 {query}
    public init(prefix: String, name: String, template: String) { self.prefix = prefix; self.name = name; self.template = template }

    /// 这一项哪里不对（设置页编辑小窗用）；others 是列表里的其他项。没问题返回 nil。
    public func problem(others: [WebEngine]) -> String? {
        let t = template.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return "网址不能为空" }
        if !t.contains("{query}") { return "网址里要有 {query}，代表要搜的字" }
        guard let u = URL(string: t.replacingOccurrences(of: "{query}", with: "x")),
              let scheme = u.scheme?.lowercased(), !scheme.isEmpty else { return "网址不对，要以 https:// 这样开头" }
        if (scheme == "http" || scheme == "https") && (u.host ?? "").isEmpty { return "网址里没有网站域名" }
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "名字不能为空" }
        if prefix.isEmpty { return "关键词不能为空" }
        if prefix.contains(" ") { return "关键词不能有空格" }
        if let o = others.first(where: { $0.prefix == prefix }) { return "关键词「\(prefix)」已经给「\(o.name)」用了" }
        return nil
    }
}

/// 配置里的 app 写法：路径（/Applications/iTerm.app，新写法）、bundle id（com.googlecode.iterm2）或 app 名（iTerm，旧写法）
public enum AppRef {
    public static func isPath(_ s: String) -> Bool { s.hasPrefix("/") || s.hasPrefix("~") }
    /// 像 bundle id：有点、没空格、不是 .app 结尾
    public static func isBundleID(_ s: String) -> Bool {
        !isPath(s) && s.contains(".") && !s.contains(" ") && !s.lowercased().hasSuffix(".app")
    }
    /// 显示用的名字。路径取文件名去掉 .app；bundle id 和 app 名原样返回（bundle id 要 AppKit 才查得到名字）
    public static func displayName(_ s: String) -> String {
        if isPath(s) { return ((s as NSString).lastPathComponent as NSString).deletingPathExtension }
        return s
    }
}

public struct Config: Sendable {
    // 热键
    public var hotkey = "cmd+space"
    public var clipboardHotkey = "cmd+shift+v"
    public var translateSelectionHotkey = "cmd+shift+d"
    public var translateWindowHotkey = "cmd+shift+f"
    public var screenshotHotkey = "cmd+shift+a"
    public var screenshotSaveDir = "~/Desktop"
    /// Dock 锁定：Dock 已经跑到别的屏时，鼠标停下后自动把它叫回来
    public var dockLockAutoSnap = false
    /// 藏菜单栏图标（只在 macOS 27 上有）：下沉框每行最多几个
    public var menubarPerRow = 8

    // 开头词
    public var filesPrefix = "fd"
    public var entriesPrefix = "j"
    public var shellPrefix = ">"
    public var web: [WebEngine] = [
        WebEngine(prefix: "s", name: "Google", template: "https://www.google.com/search?q={query}"),
        WebEngine(prefix: "bd", name: "百度", template: "https://www.baidu.com/s?wd={query}"),
    ]
    /// 没结果时的回退：files / entries / 网页引擎前缀
    public var fallbacks: [Fallback] = [
        Fallback(name: "搜文件", run: "fd {q}"), Fallback(name: "搜条目", run: "j {q}"), Fallback(name: "百度搜", run: "bd {q}"),
    ]

    // 功能开关
    public var enabled: [String: Bool] = ["apps": true, "files": true, "entries": true, "web": true,
                                          "shell": true, "clipboard": true, "translate": true]

    // app
    public var appDirs = ["/Applications", "/System/Applications", "/System/Applications/Utilities",
                          "~/Applications", "/System/Library/CoreServices/Applications",
                          "/System/Cryptexes/App/System/Applications"]
    public var aliases: [String: String] = [:]   // 别名 -> 条目 id

    // 文件
    public var fileRoots = ["~"]
    public var fileSkip = ["~/Library", "~/.Trash"]
    public var recordOnly = ["node_modules", ".git", ".venv", "venv", "__pycache__", ".cache", "DerivedData", ".gradle", "Pods"]
    public var indexHidden = true
    public var useGitignore = false
    public var repoRoots = ["~"]   // 这些文件夹下面带 .git 的都认成仓库
    public var types: [String: [String]] = [
        "dir": [],
        "img": ["png", "jpg", "jpeg", "gif", "webp", "heic", "bmp", "tiff", "svg", "ico"],
        "video": ["mp4", "mov", "mkv", "avi", "webm", "m4v"],
        "audio": ["mp3", "m4a", "wav", "flac", "aac", "ogg"],
        "doc": ["md", "txt", "pdf", "doc", "docx", "xls", "xlsx", "ppt", "pptx", "csv", "pages", "numbers", "key", "rtf"],
        "code": ["py", "rs", "ts", "tsx", "js", "jsx", "swift", "go", "java", "kt", "c", "h", "cpp", "m", "cs", "rb", "sh", "json", "toml", "yaml", "yml", "html", "css", "vue", "sql"],
        "zip": ["zip", "dmg", "tar", "gz", "tgz", "bz2", "xz", "7z", "rar", "pkg"],
        // 剪贴板
        "text": [], "url": [], "file": [],
    ]

    // 打开方式（AppRef 写法：设置页存路径，也认旧的 app 名）
    public var terminal = ""   // 空：装了 iTerm 用 iTerm，否则用系统自带的「终端」

    /// 实际用哪个终端：设置里选了就用它，没选就自动挑
    public var effectiveTerminal: String {
        if !terminal.isEmpty { return terminal }
        for d in ["/Applications", Paths.home + "/Applications"] where FileManager.default.fileExists(atPath: d + "/iTerm.app") {
            return d + "/iTerm.app"
        }
        return "/System/Applications/Utilities/Terminal.app"
    }
    public var shellNewTab = true
    public var shellReuse = true    // 尽量复用同一个标签页

    // 剪贴板
    public var clipboardMaxItems = 500
    public var clipboardExcludeApps: [String] = []

    // 翻译
    public var translateProvider = "custom"
    public var translateBaseURL = ""
    public var translateModel = ""
    public var translateTarget = "zh-Hans"

    // 外观
    public var panelWidth = 680.0
    public var visibleRows = 8

    // 按键（动作 -> 组合键），只放和默认不同的
    public var keys: [String: String] = [:]

    public init() {}

    public func isEnabled(_ feature: String) -> Bool { enabled[feature] ?? !Self.offByDefault.contains(feature) }
    /// 默认关的功能：Dock 锁定会改鼠标事件、藏菜单栏图标用了系统内部接口，只给要的人开
    public static let offByDefault: Set<String> = ["docklock", "menubar"]

    /// 读配置。文件不存在就用默认值；格式错时返回默认值和错误信息。
    public static func load(path: String = Paths.configFile) -> (Config, String?) {
        var c = Config()
        guard FileManager.default.fileExists(atPath: path) else { return (c, nil) }
        do {
            let v = try JSONC.load(path)
            c.apply(v)
            return (c, nil)
        } catch {
            return (c, "配置文件 \(Paths.shorten(path))：\(error)")
        }
    }

    mutating func apply(_ v: JSONValue) {
        if let s = v["hotkey"]?.string { hotkey = s }
        if let s = v["clipboard_hotkey"]?.string { clipboardHotkey = s }
        if let p = v["prefixes"] {
            if let s = p["files"]?.string { filesPrefix = s }
            if let s = p["entries"]?.string { entriesPrefix = s }
            if let s = p["shell"]?.string { shellPrefix = s }
        }
        if let w = v["web"]?.array {
            web = w.compactMap { e in
                guard let p = e["prefix"]?.string, let t = e["url"]?.string else { return nil }
                return WebEngine(prefix: p, name: e["name"]?.string ?? p, template: t)
            }
        }
        if let f = v["fallbacks"]?.array {
            // 新写法 {"name", "run"}；旧写法是一串关键字（files / entries / 引擎关键词），照旧认
            fallbacks = f.compactMap { e in
                if let r = e["run"]?.string { return Fallback(name: e["name"]?.string ?? r, run: r) }
                switch e.string {
                case "files"?: return Fallback(name: "搜文件", run: filesPrefix + " {q}")
                case "entries"?: return Fallback(name: "搜条目", run: entriesPrefix + " {q}")
                case let p?: return Fallback(name: (web.first { $0.prefix == p }?.name ?? p) + "搜", run: p + " {q}")
                default: return nil
                }
            }
        }
        if let e = v["enabled"]?.pairs { for (k, b) in e { if let b = b.bool { enabled[k] = b } } }
        if let a = v["apps"] {
            if let d = a["dirs"]?.stringArray { appDirs = d }
            if let t = a["terminal"]?.string { terminal = t }
        }
        if let a = v["aliases"]?.pairs { for (k, x) in a { if let s = x.string { aliases[k] = s } } }
        if let f = v["files"] {
            if let r = f["roots"]?.stringArray { fileRoots = r }
            if let r = f["skip"]?.stringArray { fileSkip = r }
            if let r = f["record_only"]?.stringArray { recordOnly = r }
            if let b = f["hidden"]?.bool { indexHidden = b }
            if let b = f["gitignore"]?.bool { useGitignore = b }
            if let t = f["types"]?.pairs { for (k, x) in t { if let a = x.stringArray { types[k] = a.map { $0.lowercased() } } } }
        }
        if let r = v["repos"]?["roots"]?.stringArray { repoRoots = r }
        if let s = v["shell"] {
            if let b = s["new_tab"]?.bool { shellNewTab = b }
            if let b = s["reuse"]?.bool { shellReuse = b }
        }
        if let c = v["clipboard"] {
            if let n = c["max_items"]?.int { clipboardMaxItems = max(10, min(n, 100_000)) }
            if let e = c["exclude_apps"]?.stringArray { clipboardExcludeApps = e }
            if let h = c["hotkey"]?.string { clipboardHotkey = h }
        }
        if let t = v["translate"] {
            if let s = t["hotkey_selection"]?.string { translateSelectionHotkey = s }
            if let s = t["hotkey_window"]?.string { translateWindowHotkey = s }
            if let s = t["provider"]?.string { translateProvider = s }
            if let s = t["base_url"]?.string { translateBaseURL = s }
            if let s = t["model"]?.string { translateModel = s }
            if let s = t["target"]?.string { translateTarget = s }
        }
        if let s = v["screenshot"] {
            if let h = s["hotkey"]?.string { screenshotHotkey = h }
            if let d = s["save_dir"]?.string, !d.isEmpty { screenshotSaveDir = d }
        }
        if let d = v["docklock"], let b = d["auto_snap"]?.bool { dockLockAutoSnap = b }
        if let m = v["menubar"], let n = m["per_row"]?.int { menubarPerRow = max(3, min(n, 20)) }
        if let a = v["appearance"] {
            if let w = a["width"]?.double { panelWidth = max(480, min(w, 1400)) }
            if let r = a["rows"]?.int { visibleRows = max(4, min(r, 20)) }
        }
        if let k = v["keys"]?.pairs { for (a, x) in k { if let s = x.string { keys[a] = s } } }
    }
}
