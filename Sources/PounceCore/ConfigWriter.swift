import Foundation

/// 把 Config 写回 config.jsonc。只改动过的键，其他内容和注释原样保留。
/// 原文件格式坏了时不覆盖，抛错。
public enum ConfigWriter {
    /// 写回。内容没变就不写（不动修改时间）。
    public static func save(_ c: Config, to path: String = Paths.configFile) throws {
        let fm = FileManager.default
        var original: String?
        if fm.fileExists(atPath: path) {
            do { original = try String(contentsOfFile: path, encoding: .utf8) }
            catch { throw JSONCError(message: "读不了配置文件：\(error.localizedDescription)") }
        }
        let text = try render(c, original: original)
        if text == original { return }
        Paths.ensure((path as NSString).deletingLastPathComponent)
        // 先写临时文件再改名，保留原文件权限
        let perms = (try? fm.attributesOfItem(atPath: path))?[.posixPermissions] as? NSNumber
        let tmp = path + ".tmp-\(getpid())"
        guard fm.createFile(atPath: tmp, contents: Data(text.utf8), attributes: [.posixPermissions: perms ?? 0o644]) else {
            throw JSONCError(message: "写不了临时文件 \(Paths.shorten(tmp))")
        }
        if rename(tmp, path) != 0 {
            let e = String(cString: strerror(errno))
            try? fm.removeItem(atPath: tmp)
            throw JSONCError(message: "替换配置文件失败：\(e)")
        }
    }

    /// 算出写回后的全文。original 为 nil 表示文件还不存在。
    public static func render(_ c: Config, original: String?) throws -> String {
        let want = tree(c), def = tree(Config())
        guard let original, !isBlank(original) else {
            let body = include(want, def, existing: nil) ?? .object([])
            let head = (original.map { $0.hasSuffix("\n") || $0.isEmpty ? $0 : $0 + "\n" }) ?? "// Pounce 配置。设置窗口改的也是这个文件。\n"
            return head + Writer.value(body, indent: "", inline: false) + "\n"
        }
        let (root, spans) = try JSONC.parseWithSpans(original)
        guard case .object = root, spans[[]] != nil else { throw JSONCError(message: "配置文件最外层不是 { }") }
        let src = Array(original.utf8)
        var ed = Editor(src: src, stripped: restoreCommas(src, Array(try JSONC.strip(original).utf8)), spans: spans)
        ed.patch(path: [], want: want, def: def, have: root)
        return ed.result()
    }

    /// strip 把 } ] 前多余的逗号也换成了空格；这里把注释外的逗号放回来，插入时才知道原文有没有逗号
    static func restoreCommas(_ src: [UInt8], _ stripped: [UInt8]) -> [UInt8] {
        var out = stripped
        let n = src.count
        var i = 0
        let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*"), quote = UInt8(ascii: "\""), bs = UInt8(ascii: "\\")
        while i < n {
            let c = src[i]
            if c == quote {
                i += 1
                while i < n && src[i] != quote { i += (src[i] == bs) ? 2 : 1 }
                i += 1
            } else if c == slash && i + 1 < n && src[i + 1] == slash {
                while i < n && src[i] != 0x0A { i += 1 }
            } else if c == slash && i + 1 < n && src[i + 1] == star {
                i += 2
                while i + 1 < n && !(src[i] == star && src[i + 1] == slash) { i += 1 }
                i += 2
            } else {
                if c == UInt8(ascii: ",") { out[i] = c }
                i += 1
            }
        }
        return out
    }

    static func isBlank(_ s: String) -> Bool {
        guard let t = try? JSONC.strip(s) else { return false }
        return t.allSatisfy { $0.isWhitespace }
    }

    // MARK: 配置的形状

    /// 节点：固定键的对象 / 键随意的字典（可以删键） / 整体替换的值
    indirect enum Node {
        case obj([(String, Node)])
        case map([(String, JSONValue)])
        case leaf(JSONValue)
        /// 只在文件里本来就有时才更新，不新加（旧写法的键，如顶层 clipboard_hotkey）
        case ifPresent(JSONValue)

        var json: JSONValue {
            switch self {
            case .obj(let m): return .object(m.map { ($0.0, $0.1.json) })
            case .map(let m): return .object(m)
            case .leaf(let v), .ifPresent(let v): return v
            }
        }
    }

    /// 键名和 Config.apply 一一对应
    static func tree(_ c: Config) -> Node {
        func s(_ x: String) -> Node { .leaf(.string(x)) }
        func b(_ x: Bool) -> Node { .leaf(.bool(x)) }
        func n(_ x: Double) -> Node { .leaf(.number(x)) }
        func a(_ x: [String]) -> Node { .leaf(.array(x.map { .string($0) })) }
        func sorted<V>(_ d: [String: V], _ f: (V) -> JSONValue) -> [(String, JSONValue)] {
            d.sorted { $0.key < $1.key }.map { ($0.key, f($0.value)) }
        }
        return .obj([
            ("hotkey", s(c.hotkey)),
            ("clipboard_hotkey", .ifPresent(.string(c.clipboardHotkey))),
            ("prefixes", .obj([("files", s(c.filesPrefix)), ("entries", s(c.entriesPrefix)), ("shell", s(c.shellPrefix))])),
            ("web", .leaf(.array(c.web.map { .object([("prefix", .string($0.prefix)), ("name", .string($0.name)), ("url", .string($0.template))]) }))),
            ("fallbacks", .leaf(.array(c.fallbacks.map { .object([("name", .string($0.name)), ("run", .string($0.run))]) }))),
            ("enabled", .map(sorted(c.enabled) { .bool($0) })),
            ("apps", .obj([("dirs", a(c.appDirs)), ("terminal", s(c.terminal))])),
            ("aliases", .map(sorted(c.aliases) { .string($0) })),
            ("files", .obj([
                ("roots", a(c.fileRoots)), ("skip", a(c.fileSkip)), ("record_only", a(c.recordOnly)),
                ("hidden", b(c.indexHidden)), ("gitignore", b(c.useGitignore)),
                ("types", .map(sorted(c.types) { .array($0.map { .string($0) }) })),
            ])),
            ("repos", .obj([("roots", a(c.repoRoots))])),
            ("shell", .obj([("new_tab", b(c.shellNewTab)), ("reuse", b(c.shellReuse))])),
            ("clipboard", .obj([("max_items", n(Double(c.clipboardMaxItems))), ("exclude_apps", a(c.clipboardExcludeApps)),
                                ("hotkey", s(c.clipboardHotkey))])),
            ("translate", .obj([
                ("hotkey_selection", s(c.translateSelectionHotkey)), ("hotkey_window", s(c.translateWindowHotkey)),
                ("provider", s(c.translateProvider)), ("base_url", s(c.translateBaseURL)),
                ("model", s(c.translateModel)), ("target", s(c.translateTarget)),
            ])),
            ("screenshot", .obj([("hotkey", s(c.screenshotHotkey)), ("save_dir", s(c.screenshotSaveDir))])),
            ("docklock", .obj([("auto_snap", b(c.dockLockAutoSnap))])),
            ("menubar", .obj([("per_row", n(Double(c.menubarPerRow)))])),
            ("appearance", .obj([("width", n(c.panelWidth)), ("rows", n(Double(c.visibleRows)))])),
            ("keys", .map(sorted(c.keys) { .string($0) })),
        ])
    }

    /// 文件里还没有这一项时，要写进去的内容（只含和默认不同的）；不用写返回 nil。
    static func include(_ want: Node, _ def: Node?, existing: JSONValue?) -> JSONValue? {
        switch want {
        case .ifPresent: return nil
        case .leaf(let v): return v == def?.json ? nil : v
        case .map(let m):
            var d: [String: JSONValue] = [:]
            if case .map(let dm)? = def { for (k, v) in dm { d[k] = v } }
            let out = m.filter { d[$0.0] != $0.1 }
            // 默认里有、现在没有的键写不出来（apply 是合并的），这里只能忽略
            return out.isEmpty ? nil : .object(out)
        case .obj(let m):
            var dm: [String: Node] = [:]
            if case .obj(let x)? = def { for (k, v) in x { dm[k] = v } }
            let out = m.compactMap { k, n in include(n, dm[k], existing: nil).map { (k, $0) } }
            return out.isEmpty ? nil : .object(out)
        }
    }

    // MARK: 在原文上改

    struct Editor {
        let src: [UInt8]
        let stripped: [UInt8]      // 注释换成空格（逗号都留着），长度和 src 一样
        let spans: [[String]: ObjectSpan]
        var edits: [(start: Int, end: Int, text: String)] = []

        mutating func patch(path: [String], want: Node, def: Node?, have: JSONValue) {
            guard let span = spans[path], case .obj(let wantM) = want else { return }
            var defM: [String: Node] = [:]
            if case .obj(let x)? = def { for (k, v) in x { defM[k] = v } }
            var adds: [(String, JSONValue)] = []
            for (k, n) in wantM {
                if let m = span.members.first(where: { $0.key == k }) {
                    update(path: path + [k], member: m, want: n, def: defM[k], have: have[k] ?? .null)
                } else if let v = include(n, defM[k], existing: nil) {
                    adds.append((k, v))
                }
            }
            insert(adds, into: span, removed: [])
        }

        mutating func update(path: [String], member m: (key: String, keyStart: Int, valueStart: Int, valueEnd: Int),
                             want: Node, def: Node?, have: JSONValue) {
            switch want {
            case .leaf(let v), .ifPresent(let v):
                if v != have { replace(m, with: v) }
            case .obj:
                if case .object = have, spans[path] != nil { patch(path: path, want: want, def: def, have: have) }
                else { replace(m, with: want.json) }
            case .map(let wm):
                guard case .object(let hm) = have, let span = spans[path] else { replace(m, with: want.json); return }
                let wantD = Dictionary(wm, uniquingKeysWith: { a, _ in a })
                var defD: [String: JSONValue] = [:]
                if case .map(let dm)? = def { for (k, v) in dm { defD[k] = v } }
                let gone = Set(hm.map { $0.0 }.filter { wantD[$0] == nil })
                // 全删光了就整个换掉
                if !gone.isEmpty && gone.count == hm.count { replace(m, with: want.json); return }
                for mm in span.members {
                    if gone.contains(mm.key) { remove(mm, in: span) }
                    else if let w = wantD[mm.key], let h = hm.first(where: { $0.0 == mm.key })?.1, w != h { replace(mm, with: w) }
                }
                let haveKeys = Set(hm.map { $0.0 })
                let adds = wm.filter { !haveKeys.contains($0.0) && defD[$0.0] != $0.1 }
                insert(adds, into: span, removed: gone)
            }
        }

        mutating func replace(_ m: (key: String, keyStart: Int, valueStart: Int, valueEnd: Int), with v: JSONValue) {
            let multi = Writer.value(v, indent: "", inline: true).count > 80
            edits.append((m.valueStart, m.valueEnd, Writer.value(v, indent: indent(at: m.keyStart), inline: !multi)))
        }

        func isSpace(_ c: UInt8) -> Bool { c == 0x20 || c == 0x09 || c == 0x0D }

        /// 这一行行首到 pos 的缩进
        func indent(at pos: Int) -> String {
            var i = pos
            while i > 0 && src[i - 1] != 0x0A { i -= 1 }
            var j = i
            while j < pos && (src[j] == 0x20 || src[j] == 0x09) { j += 1 }
            return String(decoding: src[i..<j], as: UTF8.self)
        }

        /// 删掉 map 里的一项（连同它后面的逗号；独占一行时整行删掉，含行尾注释）
        mutating func remove(_ m: (key: String, keyStart: Int, valueStart: Int, valueEnd: Int), in span: ObjectSpan) {
            var start = m.keyStart
            var ls = start
            while ls > span.open + 1 && isSpace(stripped[ls - 1]) { ls -= 1 }
            let ownLine = ls > 0 && stripped[ls - 1] == 0x0A
            if ownLine { start = ls }
            var end = m.valueEnd
            while end < span.close && isSpace(stripped[end]) { end += 1 }
            if end < span.close && stripped[end] == UInt8(ascii: ",") { end += 1 }
            while end < span.close && isSpace(stripped[end]) { end += 1 }
            if ownLine && end < span.close && stripped[end] == 0x0A { end += 1 }
            edits.append((start, end, ""))
        }

        /// 往对象里加新成员：接在最后一个（没被删的）成员后面，行尾注释留在原来那一项上
        mutating func insert(_ adds: [(String, JSONValue)], into span: ObjectSpan, removed: Set<String>) {
            guard !adds.isEmpty else { return }
            let multiline = src[span.open..<span.close].contains(0x0A)
            let outer = indent(at: span.open)
            let keep = span.members.filter { !removed.contains($0.key) }
            let inner = keep.first.map { indent(at: $0.keyStart) } ?? span.members.first.map { indent(at: $0.keyStart) } ?? outer + "  "
            func member(_ kv: (String, JSONValue), _ ind: String, _ inl: Bool) -> String {
                Writer.string(kv.0) + ": " + Writer.value(kv.1, indent: ind, inline: inl)
            }
            guard let last = keep.last else {
                // 空对象：接在 { 后面
                if multiline {
                    edits.append((span.open + 1, span.open + 1, "\n" + adds.map { inner + member($0, inner, false) }.joined(separator: ",\n")))
                } else {
                    let body = " " + adds.map { member($0, "", true) }.joined(separator: ", ") + " "
                    // { } 中间只有空格时把空格换掉；有注释就原样留着
                    let pure = src[(span.open + 1)..<span.close].allSatisfy { isSpace($0) }
                    edits.append((span.open + 1, pure ? span.close : span.open + 1, body))
                }
                return
            }
            var anchor = last.valueEnd
            var j = anchor
            while j < span.close && isSpace(stripped[j]) { j += 1 }
            let hasComma = j < span.close && stripped[j] == UInt8(ascii: ",")
            if hasComma { anchor = j + 1 } else { edits.append((last.valueEnd, last.valueEnd, ",")) }
            if multiline {
                // 这一行剩下的只有空白/注释，就插到行尾
                var k = anchor
                while k < span.close && isSpace(stripped[k]) { k += 1 }
                let at = (k < span.close && stripped[k] == 0x0A) ? k : anchor
                let text = adds.map { "\n" + inner + member($0, inner, false) }.joined(separator: ",") + (hasComma ? "," : "")
                edits.append((at, at, text))
            } else {
                let text = adds.map { " " + member($0, "", true) }.joined(separator: ",") + (hasComma ? "," : "")
                edits.append((anchor, anchor, text))
            }
        }

        func result() -> String {
            var out = src
            // 从后往前改；同一位置先插后面的（edits 里后加的排后）
            let order = edits.enumerated().sorted { a, b in
                a.element.start != b.element.start ? a.element.start > b.element.start : a.offset > b.offset
            }
            for (_, e) in order { out.replaceSubrange(e.start..<e.end, with: Array(e.text.utf8)) }
            return String(decoding: out, as: UTF8.self)
        }
    }

    // MARK: 输出 JSON

    enum Writer {
        static func string(_ s: String) -> String {
            var o = "\""
            for u in s.unicodeScalars {
                switch u {
                case "\"": o += "\\\""
                case "\\": o += "\\\\"
                case "\n": o += "\\n"
                case "\r": o += "\\r"
                case "\t": o += "\\t"
                default:
                    if u.value < 0x20 { o += String(format: "\\u%04x", u.value) } else { o.unicodeScalars.append(u) }
                }
            }
            return o + "\""
        }

        /// inline=true 写成一行；否则对象分行，数组里全是简单值时仍写一行
        static func value(_ v: JSONValue, indent: String, inline: Bool) -> String {
            switch v {
            case .string(let s): return string(s)
            case .bool(let b): return b ? "true" : "false"
            case .null: return "null"
            case .number(let d):
                if d == d.rounded(), abs(d) < 1e15 { return String(Int(d)) }
                return String(d)
            case .array(let a):
                if a.isEmpty { return "[]" }
                let simple = a.allSatisfy { if case .object = $0 { return false }; if case .array = $0 { return false }; return true }
                if inline || simple { return "[" + a.map { value($0, indent: indent, inline: true) }.joined(separator: ", ") + "]" }
                let ind = indent + "  "
                return "[\n" + a.map { ind + value($0, indent: ind, inline: true) }.joined(separator: ",\n") + ",\n" + indent + "]"
            case .object(let m):
                if m.isEmpty { return "{}" }
                if inline { return "{ " + m.map { string($0.0) + ": " + value($0.1, indent: indent, inline: true) }.joined(separator: ", ") + " }" }
                let ind = indent + "  "
                return "{\n" + m.map { ind + string($0.0) + ": " + value($0.1, indent: ind, inline: false) }.joined(separator: ",\n") + "\n" + indent + "}"
            }
        }
    }
}
