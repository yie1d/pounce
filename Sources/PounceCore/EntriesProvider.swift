import Foundation

/// 自己的条目（原 jst）。规则：
/// - 字典是一层，字符串（或数字）是值，可以一直往下嵌套
/// - `_do`：paste（默认）/ open / copy / run，写在哪层下面都跟着用，离值最近的说了算
/// - `_desc`：说明；`_v`：值本身（要给单个值写 _do / _desc 时用）
/// - `_` 开头的键是设置，不出现在列表里；名字里不能有空格
public final class EntriesProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.entries]

    public struct Node: Sendable {
        public var name: String
        public var path: [String]
        public var desc: String
        public var action: EntryAction
        public var value: String?          // 叶子才有
        public var children: [Node]?       // 一层才有
        public var isLeaf: Bool { children == nil }
        public var pathString: String { path.joined(separator: "/") }
    }

    private var root = Node(name: "", path: [], desc: "", action: .paste, value: nil, children: [])
    private var flat: [(node: Node, cand: Candidate)] = []
    public private(set) var loadError: String?
    private var file = Paths.entriesFile
    private var mtime: Date?
    private var prefix = "j"
    private let lock = NSLock()

    public init(file: String? = nil) { if let file { self.file = file } }

    public func reload(config: Config) {
        lock.lock(); prefix = config.entriesPrefix; lock.unlock()
        load(force: true)
    }

    public var filePath: String { file }

    /// 文件改过才重新读。
    public func load(force: Bool = false) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: file)
        let m = attrs?[.modificationDate] as? Date
        lock.lock(); let same = (m == mtime) && !force; lock.unlock()
        if same { return }
        var newRoot = Node(name: "", path: [], desc: "", action: .paste, value: nil, children: [])
        var err: String?
        if attrs != nil {
            do {
                let v = try JSONC.load(file)
                newRoot = try Self.build(name: "", raw: v, path: [], inherited: .paste)
            } catch {
                err = "条目文件读取失败：\(error)"
            }
        }
        var f: [(Node, Candidate)] = []
        func walk(_ n: Node) {
            for c in n.children ?? [] {
                // 主字段：完整路径 account/sy/pwd；也放上说明，方便用中文说明搜
                var names = [c.pathString]
                if !c.desc.isEmpty { names.append(c.desc) }
                f.append((c, Candidate(names: names, segmentSeparator: "/")))
                walk(c)
            }
        }
        walk(newRoot)
        lock.lock()
        if err == nil { root = newRoot; flat = f.map { (node: $0.0, cand: $0.1) } }   // 出错时保留旧条目
        loadError = err
        mtime = m
        lock.unlock()
    }

    static func build(name: String, raw: JSONValue, path: [String], inherited: EntryAction) throws -> Node {
        let where_ = path.isEmpty ? "顶层" : path.joined(separator: " › ")
        if !path.isEmpty && (name.isEmpty || name.contains(" ")) {
            throw JSONCError(message: "「\(where_)」：名字里不能有空格，也不能为空")
        }
        switch raw {
        case .string, .number:
            return Node(name: name, path: path, desc: "", action: inherited, value: raw.string ?? "", children: nil)
        case .object(let pairs):
            for (k, _) in pairs where k.hasPrefix("_") && !["_do", "_desc", "_v"].contains(k) {
                throw JSONCError(message: "「\(where_)」：不认识的设置 \(k)，只有 _do、_desc、_v")
            }
            var action = inherited
            if let d = raw["_do"] {
                guard let s = d.string, let a = EntryAction(rawValue: s) else {
                    throw JSONCError(message: "「\(where_)」：_do 只能是 paste、open、copy、run、exec")
                }
                action = a
            }
            let desc = raw["_desc"]?.string ?? ""
            let kids = pairs.filter { !$0.0.hasPrefix("_") }
            if let v = raw["_v"] {
                if !kids.isEmpty { throw JSONCError(message: "「\(where_)」：有 _v 就是一个值，不能再放子项") }
                guard let s = v.string else { throw JSONCError(message: "「\(where_)」：_v 要是字符串或数字") }
                return Node(name: name, path: path, desc: desc, action: action, value: s, children: nil)
            }
            let children = try kids.map { try build(name: $0.0, raw: $0.1, path: path + [$0.0], inherited: action) }
            return Node(name: name, path: path, desc: desc, action: action, value: nil, children: children)
        default:
            throw JSONCError(message: "「\(where_)」：值只能是字符串、数字或字典")
        }
    }

    public func node(at path: [String]) -> Node? {
        lock.lock(); defer { lock.unlock() }
        var n = root
        for p in path {
            guard let c = n.children?.first(where: { $0.name == p }) else { return nil }
            n = c
        }
        return n
    }

    // MARK: 搜索

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        load()
        lock.lock(); let list = flat; let err = loadError; let r = root; let pre = prefix; lock.unlock()
        var out: [Item] = []
        if let err { out.append(Item(id: "entries:error", kind: .message, title: err, subtitle: "按 ↩ 打开文件修改", icon: .symbol("exclamationmark.triangle"), payload: .command("entries.edit"))) }

        let text = q.text.trimmingCharacters(in: .whitespaces)
        // j edit
        if "edit".hasPrefix(text.lowercased()), !text.isEmpty {
            out.append(editItem(score: text.lowercased() == "edit" ? Ranker.exactBase * 2 : 0))
        }
        // j add <路径> <值>
        if text.lowercased() == "add" || text.lowercased().hasPrefix("add ") {
            out.append(addItem(text: text, prefix: pre))
            return out
        }
        // 进到某一层：输入以 / 结尾，如 account/ 或 account/sy/
        if let firstTerm = q.terms.first, firstTerm.hasSuffix("/") {
            let path = firstTerm.split(separator: "/").map(String.init)
            if let n = node(at: path), !n.isLeaf {
                let rest = Array(q.terms.dropFirst())
                let scoped = list.filter { $0.node.path.count > path.count && Array($0.node.path.prefix(path.count)) == path }
                if rest.isEmpty {
                    out += (n.children ?? []).map { item(for: $0, score: 0, highlights: []) }
                } else {
                    out += rank(scoped, rest)
                }
                return out
            }
        }
        if q.terms.isEmpty {
            out += (r.children ?? []).map { item(for: $0, score: 0, highlights: []) }
            out.append(editItem(score: -1))
            return out
        }
        out += rank(list, q.terms)
        return out
    }

    func rank(_ list: [(node: Node, cand: Candidate)], _ terms: [String]) -> [Item] {
        var out: [Item] = []
        for e in list {
            guard let s = Ranker.score(terms, e.cand) else { continue }
            // 标题是最后一段，把高亮换算到标题上
            let full = e.node.pathString
            let titleStart = full.count - e.node.name.count
            let hl = s.highlights.filter { $0 >= titleStart }.map { $0 - titleStart }
            // 叶子比层略靠前
            out.append(item(for: e.node, score: s.score + (e.node.isLeaf ? 200 : 150), highlights: hl))
        }
        return out
    }

    public func item(for n: Node, score: Int, highlights: [Int]) -> Item {
        let parent = n.path.dropLast().joined(separator: " › ")
        if !n.isLeaf {
            let count = n.children?.count ?? 0
            let sub = [n.desc, "\(count) 项", parent].filter { !$0.isEmpty }.joined(separator: " · ")
            return Item(id: "entry:" + n.pathString, kind: .entryGroup, title: n.name, subtitle: sub,
                        icon: .symbol("folder"), payload: .entryGroup(path: n.path), highlights: highlights, score: score,
                        accessory: "›")
        }
        let v = n.value ?? ""
        let concealed = n.action == .paste || n.action == .copy
        var sub: String
        var icon: Icon
        switch n.action {
        case .open:
            let expanded = Paths.expand(v)
            if v.hasPrefix("/") || v.hasPrefix("~") {
                icon = FileManager.default.fileExists(atPath: expanded) ? .file(expanded) : .symbol("questionmark.folder")
                sub = n.desc.isEmpty ? v : n.desc + " · " + v
            } else {
                icon = .symbol("globe"); sub = n.desc.isEmpty ? v : n.desc + " · " + v
            }
        case .run:
            icon = .symbol("terminal"); sub = n.desc.isEmpty ? v : n.desc + " · " + v
        case .exec:
            icon = .symbol("gearshape.2"); sub = n.desc.isEmpty ? v : n.desc + " · " + v
        case .paste:
            icon = .symbol("key.fill"); sub = n.desc
        case .copy:
            icon = .symbol("doc.on.doc"); sub = n.desc
        }
        if !parent.isEmpty { sub = sub.isEmpty ? parent : sub + " · " + parent }
        return Item(id: "entry:" + n.pathString, kind: .entry, title: n.name, subtitle: sub, icon: icon,
                    payload: .entry(path: n.path, value: v, action: n.action), highlights: highlights, score: score,
                    concealed: concealed)
    }

    func editItem(score: Int) -> Item {
        Item(id: "entries:edit", kind: .command, title: "edit", subtitle: "编辑条目文件 " + Paths.shorten(file),
             icon: .symbol("square.and.pencil"), payload: .command("entries.edit"), score: score)
    }

    func addItem(text: String, prefix: String) -> Item {
        let parts = text.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 3 else {
            return Item(id: "entries:add", kind: .message, title: "加条目：\(prefix) add <路径> <值>",
                        subtitle: "例如 \(prefix) add url/jira https://jira.example.com", icon: .symbol("plus"))
        }
        let path = parts[1].split(separator: "/").map(String.init)
        let exists = node(at: path) != nil
        return Item(id: "entries:add", kind: .command, title: "加条目 " + path.joined(separator: " › "),
                    subtitle: exists ? "已经有了，回车会先问要不要覆盖" : "回车写进条目文件",
                    icon: .symbol("plus.circle"), payload: .command("entries.add\t" + parts[1] + "\t" + parts[2]))
    }

    // MARK: 写回文件（保留注释）

    public enum AddResult: Equatable { case added, replaced, isGroup, invalidPath, failed(String) }

    /// 把 value 写到 path。已存在且 overwrite=false 时返回 .replaced 之前要先确认，调用方先用 node(at:) 判断。
    public func add(path: [String], value: String) -> AddResult {
        guard !path.isEmpty, path.allSatisfy({ !$0.isEmpty && !$0.contains(" ") && !$0.hasPrefix("_") }) else { return .invalidPath }
        let fm = FileManager.default
        var text = (try? String(contentsOfFile: file, encoding: .utf8)) ?? ""
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { text = "{\n}\n" }
        do {
            let (_, spans) = try JSONC.parseWithSpans(text)
            var bytes = Array(text.utf8)
            let encoded = Self.quote(value)
            // 最深的已存在的一层
            var depth = 0
            while depth < path.count, spans[Array(path.prefix(depth + 1))] != nil { depth += 1 }
            let parentPath = Array(path.prefix(depth))
            guard let parent = spans[parentPath] else { return .failed("找不到要写入的位置") }
            if depth < path.count, let m = parent.members.first(where: { $0.key == path[depth] }) {
                // 这个名字已存在且不是对象：是一个值
                guard depth == path.count - 1 else { return .failed("「\(path.prefix(depth + 1).joined(separator: " › "))」是一个值，不能往下加") }
                bytes.replaceSubrange(m.valueStart..<m.valueEnd, with: Array(encoded.utf8))
                try write(bytes, fm)
                load(force: true)
                return .replaced
            }
            if depth == path.count {
                // 目标本身是对象
                if let vSpan = spans[path]?.members.first(where: { $0.key == "_v" }) {
                    bytes.replaceSubrange(vSpan.valueStart..<vSpan.valueEnd, with: Array(encoded.utf8))
                    try write(bytes, fm); load(force: true); return .replaced
                }
                return .isGroup
            }
            // 拼出缺的那几层
            let rest = Array(path[depth...])
            var snippet = encoded
            for k in rest.dropFirst().reversed() { snippet = "{ \(Self.quote(k)): \(snippet) }" }
            let indent = Self.indent(of: parent, in: bytes)
            let line = indent + Self.quote(rest[0]) + ": " + snippet + ","
            // 上一个成员后面没有逗号就补一个
            if let last = parent.members.last {
                var k = last.valueEnd
                let stripped = try JSONC.stripBytes(bytes)
                var hasComma = false
                // 多余的逗号在 stripped 里被换成了空格，看原文就知道
                while k < stripped.count, [0x20, 0x09, 0x0A, 0x0D].contains(stripped[k]) {
                    if bytes[k] == UInt8(ascii: ",") { hasComma = true }
                    k += 1
                }
                if k < stripped.count, stripped[k] == UInt8(ascii: ",") { hasComma = true }
                if !hasComma {
                    bytes.insert(UInt8(ascii: ","), at: last.valueEnd)
                }
            }
            // 重新解析拿 } 的新位置
            let (_, spans2) = try JSONC.parseWithSpans(String(decoding: bytes, as: UTF8.self))
            guard let p2 = spans2[parentPath] else { return .failed("找不到要写入的位置") }
            // 插到 } 所在行的行首（} 前面只有空白时），否则直接插在 } 前
            var lineStart = p2.close
            while lineStart > 0, bytes[lineStart - 1] == 0x20 || bytes[lineStart - 1] == 0x09 { lineStart -= 1 }
            if lineStart > 0, bytes[lineStart - 1] == 0x0A {
                bytes.insert(contentsOf: Array((line + "\n").utf8), at: lineStart)
            } else {
                bytes.insert(contentsOf: Array(("\n" + line + "\n").utf8), at: p2.close)
            }
            // 写之前确认还能解析
            _ = try JSONC.parse(String(decoding: bytes, as: UTF8.self))
            try write(bytes, fm)
            load(force: true)
            return .added
        } catch {
            return .failed("\(error)")
        }
    }

    func write(_ bytes: [UInt8], _ fm: FileManager) throws {
        Paths.ensure((file as NSString).deletingLastPathComponent)
        let tmp = file + ".tmp"
        guard fm.createFile(atPath: tmp, contents: Data(bytes), attributes: [.posixPermissions: 0o600]) else {
            throw JSONCError(message: "写不了 \(Paths.shorten(file))")
        }
        if fm.fileExists(atPath: file) {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: file), withItemAt: URL(fileURLWithPath: tmp))
        } else {
            try fm.moveItem(atPath: tmp, toPath: file)
        }
    }

    static func indent(of span: ObjectSpan, in bytes: [UInt8]) -> String {
        func lineIndent(at pos: Int) -> String {
            var s = pos
            while s > 0, bytes[s - 1] != 0x0A { s -= 1 }
            var e = s
            while e < bytes.count, bytes[e] == 0x20 || bytes[e] == 0x09 { e += 1 }
            return String(decoding: bytes[s..<e], as: UTF8.self)
        }
        if let last = span.members.last { return lineIndent(at: last.keyStart) }
        return lineIndent(at: span.close) + "  "
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for c in s.unicodeScalars {
            switch c {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\t": out += "\\t"
            case "\r": out += "\\r"
            default:
                if c.value < 0x20 { out += String(format: "\\u%04x", c.value) } else { out.unicodeScalars.append(c) }
            }
        }
        return out + "\""
    }
}
