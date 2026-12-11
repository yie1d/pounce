import Foundation

/// 解析后的一次查询。
public struct Query: Sendable, Equatable {
    public var raw: String            // 输入框原文
    public var mode: Mode
    public var text: String           // 去掉开头词后的文字（原样，含大小写）
    public var terms: [String]        // 按空白切开、去掉过滤词后的词（原样大小写）
    public var types: [String]        // 类型过滤：「pdf」是扩展名（.pdf），「:img」是类型组（:img）；都小写
    public var webEngine: WebEngine?  // mode == .web 时
    public var prefixLength: Int      // 开头词（含空格）占了几个字符，UI 用来显示标签
    public var sub = ""                // .process：port 还是 kill
    public var typeHint: String?       // 正在打的最后一个词是 :xx 或 .xx：给提示（原样，带前缀）
    public var shellDir: String?       // .shell：在这个文件夹里跑（文件夹标签里打 >，或 ~/x/ > cmd）
    public var scopes: [String] = []
    /// 和 scopes 一一对应：true 是从 proj/app 这种连写的路径里切出来的，固定路径——
    /// 文件夹名要完全一样，只找它直接下一层；false 是单独写的 proj/，往里所有层都找
    public var directScopes: [Bool] = []  // fd 里以 / 结尾的词：只在这些文件夹里搜（myapp/、~/code/myapp/）

    public init(raw: String, mode: Mode, text: String, terms: [String], types: [String] = [], webEngine: WebEngine? = nil, prefixLength: Int = 0) {
        self.raw = raw; self.mode = mode; self.text = text; self.terms = terms; self.types = types
        self.webEngine = webEngine; self.prefixLength = prefixLength
    }

    /// 规范化后的查询串（学习排序的 key）
    public var normalized: String {
        terms.joined(separator: " ").lowercased()
    }
    public var isEmpty: Bool { terms.isEmpty && types.isEmpty && scopes.isEmpty }
}

public enum QueryParser {
    /// forced：热键强制的模式（剪贴板）。
    public static func parse(_ raw: String, config: Config, forced: Mode? = nil) -> Query {
        if let forced {
            return make(raw: raw, mode: forced, text: raw, prefixLen: 0, typeFilters: true)
        }
        let trimmedLead = raw.drop(while: { $0 == " " })
        let s = String(trimmedLead)

        // > 命令：">" 后面可以不带空格
        if config.isEnabled("shell"), !config.shellPrefix.isEmpty, s.hasPrefix(config.shellPrefix) {
            let rest = String(s.dropFirst(config.shellPrefix.count)).trimmingCharacters(in: .whitespaces)
            return Query(raw: raw, mode: .shell, text: rest, terms: rest.isEmpty ? [] : [rest], prefixLength: raw.count - rest.count)
        }
        // 路径浏览
        if s.hasPrefix("/") || s.hasPrefix("~/") || s == "~" || s.lowercased().hasPrefix("file://") {
            // ~/x/ :dir：路径后面的 :类型 只看这类
            var toks = s.components(separatedBy: " ")
            var tail: [String] = []
            while toks.count > 1, let l = toks.last, l.hasPrefix(":") { tail.insert(toks.removeLast(), at: 0) }
            if !tail.isEmpty {
                var q = Query(raw: raw, mode: .browse, text: toks.joined(separator: " "), terms: [toks.joined(separator: " ")])
                let (types, hint) = TypeGroups.parseColon(tail, endsWithSpace: s.hasSuffix(" "), groups: config.types)
                q.types = types; q.typeHint = hint
                return q
            }
            // ~/x/ > cmd：路径后面空格加 >，在这个文件夹里跑命令
            if config.isEnabled("shell"), !config.shellPrefix.isEmpty, let r = s.range(of: " " + config.shellPrefix) {
                let dir = String(s[..<r.lowerBound]).trimmingCharacters(in: .whitespaces)
                var isDir: ObjCBool = false
                if FileManager.default.fileExists(atPath: Paths.expand(dir), isDirectory: &isDir), isDir.boolValue {
                    return shellQuery(raw: raw, text: String(s[r.upperBound...]), dir: Paths.expand(dir))
                }
            }
            return Query(raw: raw, mode: .browse, text: s, terms: [s])
        }
        // 开头词 + 空格
        if let sp = s.firstIndex(of: " ") {
            let head = String(s[..<sp])
            let rest = String(s[s.index(after: sp)...])
            let plen = raw.count - rest.count
            if config.isEnabled("files"), head == config.filesPrefix {
                return make(raw: raw, mode: .files, text: rest, prefixLen: plen, typeFilters: true, groups: config.types)
            }
            if config.isEnabled("process"), head == "port" || head == "kill" {
                let t = rest.trimmingCharacters(in: .whitespaces)
                var q = Query(raw: raw, mode: .process, text: t, terms: t.isEmpty ? [] : [t], prefixLength: plen)
                q.sub = head
                return q
            }
            if config.isEnabled("entries"), head == config.entriesPrefix {
                return make(raw: raw, mode: .entries, text: rest, prefixLen: plen, typeFilters: false)
            }
            if config.isEnabled("web"), let eng = config.web.first(where: { $0.prefix == head }) {
                let t = rest.trimmingCharacters(in: .whitespaces)
                return Query(raw: raw, mode: .web, text: t, terms: t.isEmpty ? [] : [t], webEngine: eng, prefixLength: plen)
            }
        }
        return make(raw: raw, mode: .apps, text: s, prefixLen: raw.count - s.count, typeFilters: false)
    }

    /// 在某个文件夹里跑命令的 > 查询
    public static func shellQuery(raw: String, text: String, dir: String) -> Query {
        let t = text.trimmingCharacters(in: .whitespaces)
        var q = Query(raw: raw, mode: .shell, text: t, terms: t.isEmpty ? [] : [t], prefixLength: raw.count - t.count)
        q.shellDir = dir
        return q
    }

    static func make(raw: String, mode: Mode, text: String, prefixLen: Int, typeFilters: Bool, groups: [String: [String]] = [:]) -> Query {
        var terms: [String] = []
        var types: [String] = []
        var scopes: [String] = []
        var words = text.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        var nameTerms: [String] = []
        var directs: [Bool] = []   // 从路径里切出来的名字，一定当名字（不当类型）
        if mode == .files {
            // 带 / 的词是范围：以 / 结尾就整个是范围；否则在最后一个 / 切开，前面是范围、后面是名字
            // （fd ~/x/18- 就是在 ~/x 里搜 18-）。~/ 或 / 开头的完整路径里可能有空格：往后拼到最后一个带 / 的词
            func isFilter(_ w: String) -> Bool { w.hasPrefix(".") || w.hasPrefix("/") || w.hasPrefix("~/") }
            var rest: [String] = []
            var i = 0
            while i < words.count {
                var w = words[i]
                var next = i + 1
                if w.hasPrefix("/") || w.hasPrefix("~/") {
                    var j = i + 1, end = i
                    while j < words.count, !isFilter(words[j]) { if words[j].contains("/") { end = j }; j += 1 }
                    if end > i, !w.hasSuffix("/") { w = words[i...end].joined(separator: " "); next = end + 1 }
                }
                i = next
                guard w.count > 1, let slash = w.lastIndex(of: "/") else { rest.append(w); continue }
                if slash == w.index(before: w.endIndex) { scopes.append(w); directs.append(false); continue }
                let dir = String(w[...slash]), name = String(w[w.index(after: slash)...])
                if dir == "/" { rest.append(w); continue }   // /foo：根目录不在索引里，照旧当名字
                scopes.append(dir)
                directs.append(true)
                nameTerms.append(name)
            }
            words = rest
        }
        var typeHint: String?
        let endsWithSpace = text.hasSuffix(" ") || text.hasSuffix("\t")
        for (i, w) in words.enumerated() {
            let isLast = i == words.count - 1 && !endsWithSpace
            // :类型组，哪个位置都行（fd :dir、fd x :img、fd myapp/ :code）
            if mode == .files, w.hasPrefix(":") {
                let (t, h) = TypeGroups.parseColon([w], endsWithSpace: !isLast, groups: groups)
                types += t
                if let h { typeHint = h }
                continue
            }
            // 点开头是扩展名，但第一个词不算（fd .env 搜名叫 .env 的文件）；前面有范围时算（fd myapp/ .py）
            if typeFilters, i > 0 || !scopes.isEmpty, w.count > 1, w.hasPrefix("."), !w.dropFirst().contains(".") {
                types.append(w.dropFirst().lowercased())
                if mode == .files, isLast { typeHint = w }
            } else if typeFilters, i == 0, words.count == 1, w.count > 1, w.hasPrefix("."), mode == .clipboard {
                // 剪贴板里只打 .image 也当类型
                types.append(w.dropFirst().lowercased())
            } else {
                terms.append(w)
            }
        }
        terms = nameTerms + terms
        var q = Query(raw: raw, mode: mode, text: text, terms: terms, types: types, prefixLength: prefixLen)
        q.scopes = scopes
        q.directScopes = directs
        q.typeHint = typeHint
        return q
    }

    /// 像不像网址：有协议，或 域名/路径 的样子
    public static func looksLikeURL(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.contains(" ") else { return nil }
        let lower = t.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: t)?.host != nil ? t : nil
        }
        // 域名：至少一个点，点后面是 2~10 个字母的顶级域
        let hostPart = t.split(separator: "/", maxSplits: 1).first.map(String.init) ?? t
        let host = hostPart.split(separator: ":").first.map(String.init) ?? hostPart
        let labels = host.split(separator: ".")
        guard labels.count >= 2, let tld = labels.last, (2...10).contains(tld.count), tld.allSatisfy({ $0.isLetter && $0.isASCII }) else {
            // IP 地址
            let parts = host.split(separator: ".")
            if parts.count == 4, parts.allSatisfy({ Int($0).map { (0...255).contains($0) } ?? false }) { return "http://" + t }
            return nil
        }
        guard labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" } }) else { return nil }
        // 排除 foo.md 这种文件名：顶级域是常见扩展名时不认
        let fileExts: Set<String> = ["md", "txt", "py", "rs", "js", "ts", "json", "html", "swift", "go", "sh", "png", "jpg", "pdf", "zip", "dmg", "log", "csv", "yaml", "yml", "toml", "app", "c", "h"]
        if fileExts.contains(tld.lowercased()) && !t.contains("/") { return nil }
        return "https://" + t
    }
}


/// 类型组（:dir :img :video ……）：名字、别名、提示里的说明。
public enum TypeGroups {
    /// 提示里的顺序和说明；配置里自己加的排在后面
    public static let builtin: [(name: String, label: String)] = [
        ("dir", "文件夹"), ("img", "图片"), ("video", "视频"), ("audio", "音频"), ("doc", "文档"), ("code", "代码"), ("zip", "压缩包"),
    ]
    static let aliases = ["folder": "dir", "image": "img", "pic": "img"]
    /// 剪贴板用的，不当文件类型组
    static let reserved: Set<String> = ["text", "url", "file"]

    /// 名字 -> 规范名；不认识返回 nil
    public static func canonical(_ name: String, groups: [String: [String]]) -> String? {
        // 自己配了同名的组就用自己的，别名不顶掉它
        if !reserved.contains(name), let g = groups[name], !g.isEmpty { return name }
        let n = aliases[name] ?? name
        if n == "dir" { return n }
        if reserved.contains(n) { return nil }
        if let g = groups[n], !g.isEmpty { return n }
        return nil
    }

    /// 全部能用的类型组（提示用）
    public static func all(groups: [String: [String]]) -> [(name: String, label: String, exts: [String])] {
        var out = builtin.compactMap { b -> (String, String, [String])? in
            b.name == "dir" ? (b.name, b.label, []) : (groups[b.name].map { (b.name, b.label, $0) })
        }
        let known = Set(builtin.map(\.name))
        for k in groups.keys.sorted() where !known.contains(k) && !reserved.contains(k) && !(groups[k] ?? []).isEmpty {
            out.append((k, "自定义", groups[k] ?? []))
        }
        return out
    }

    /// 解析 :xx 词。认识的加进 types（带冒号）；最后一个词还在打（后面没空格）又不认识，就当提示
    static func parseColon(_ words: [String], endsWithSpace: Bool, groups: [String: [String]]) -> (types: [String], hint: String?) {
        var types: [String] = [], hint: String?
        for (i, w) in words.enumerated() {
            let name = String(w.dropFirst()).lowercased()
            let isLast = i == words.count - 1 && !endsWithSpace
            if let c = canonical(name, groups: groups) { types.append(":" + c) }
            else if isLast { hint = w }
        }
        return (types, hint)
    }
}
