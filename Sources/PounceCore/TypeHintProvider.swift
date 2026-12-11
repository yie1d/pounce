import Foundation

/// fd 里打 :xx 时列出类型组，打 .xx 时列出最近用过的扩展名（最多 5 个）。↩ / Tab 补进输入框。
public final class TypeHintProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.files, .browse]
    private let lock = NSLock()
    private var groups: [String: [String]] = Config().types
    private var recent: [String] = []
    private let file: String

    public init(file: String? = nil) {
        self.file = file ?? Paths.dataDir + "/recent-exts.json"
        if let d = FileManager.default.contents(atPath: self.file), let a = try? JSONDecoder().decode([String].self, from: d) { recent = a }
    }

    public func reload(config: Config) { lock.lock(); groups = config.types; lock.unlock() }

    /// 用过的扩展名记下来，最新的在前，最多 20 个
    public func noteExtensions(_ exts: [String]) {
        guard !exts.isEmpty else { return }
        lock.lock()
        for e in exts.reversed() { recent.removeAll { $0 == e }; recent.insert(e, at: 0) }
        if recent.count > 20 { recent.removeLast(recent.count - 20) }
        let snap = recent
        lock.unlock()
        Paths.ensure((file as NSString).deletingLastPathComponent)
        if let d = try? JSONEncoder().encode(snap) { try? d.write(to: URL(fileURLWithPath: file)) }
    }

    static let symbols = ["dir": "folder", "img": "photo", "video": "film", "audio": "music.note", "doc": "doc.text", "code": "chevron.left.forwardslash.chevron.right", "zip": "archivebox"]

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        guard let hint = q.typeHint, let head = hint.first else { return [] }
        let prefix = String(hint.dropFirst()).lowercased()
        lock.lock(); let g = groups; let r = recent; lock.unlock()
        var out: [Item] = []
        if head == ":" {
            for (k, t) in TypeGroups.all(groups: g).enumerated() where prefix.isEmpty || t.name.hasPrefix(prefix) {
                let exts = t.exts.prefix(6).joined(separator: " ") + (t.exts.count > 6 ? " …" : "")
                out.append(Item(id: "hint::" + t.name, kind: .typeHint, title: ":" + t.name,
                                subtitle: exts.isEmpty ? t.label : t.label + " · " + exts,
                                icon: .symbol(Self.symbols[t.name] ?? "tag"), payload: .command(":" + t.name),
                                score: Ranker.exactBase * 16 - k, latched: true))
            }
        } else if head == "." {
            for (k, e) in r.enumerated() where e.hasPrefix(prefix) && e != prefix {
                out.append(Item(id: "hint:." + e, kind: .typeHint, title: "." + e, subtitle: "最近用过的扩展名",
                                icon: .symbol("clock"), payload: .command("." + e), score: Ranker.exactBase * 16 - k, latched: true))
                if out.count >= 5 { break }
            }
        }
        return out
    }
}
