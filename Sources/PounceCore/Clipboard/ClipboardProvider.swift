import Foundation

/// 剪贴板历史数据源（⌘⇧V 进入的剪贴板模式）。最近的在最上面。
public final class ClipboardProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.clipboard]
    public let store: ClipboardStore?
    public let recorder: ClipboardRecorder?
    public let openError: String?
    private var maxItems = 500
    private var excluded: [String] = []
    private let lock = NSLock()

    /// store 为 nil 时打开默认位置的库
    public init(store: ClipboardStore? = nil) {
        if let store {
            self.store = store; openError = nil
        } else {
            do { self.store = try ClipboardStore.openDefault(); openError = nil }
            catch { self.store = nil; openError = "\(error)" }
        }
        recorder = self.store.map(ClipboardRecorder.init)
    }

    public func reload(config: Config) {
        lock.lock(); maxItems = config.clipboardMaxItems; excluded = config.clipboardExcludeApps; lock.unlock()
    }

    public var settings: (maxItems: Int, excluded: [String]) {
        lock.lock(); defer { lock.unlock() }
        return (maxItems, excluded)
    }

    /// 记一次剪贴板内容（在后台线程调用）
    public func record(_ c: ClipboardContent) -> ClipboardRecorder.Result {
        guard let recorder else { return .failed(openError ?? "剪贴板库没打开") }
        let s = settings
        return recorder.record(c, maxItems: s.maxItems, excluded: s.excluded)
    }

    /// 查询词 → (词, 类型)。认得的点开头词当类型，不认得的（如 .env）当普通词。
    public static func split(_ q: Query) -> (terms: [String], types: [ClipType]) {
        var terms = q.terms
        var types: [ClipType] = []
        for t in q.types {
            if let c = ClipType(rawValue: t) { types.append(c) } else { terms.append("." + t) }
        }
        return (terms, types)
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        guard let store else {
            return [Item(id: "clipboard:error", kind: .message, title: "剪贴板历史打不开", subtitle: openError ?? "", icon: .symbol("exclamationmark.triangle"))]
        }
        let (terms, types) = Self.split(q)
        let list: [ClipItem]
        do { list = try store.query(terms: terms, types: types, limit: limit) }
        catch { return [Item(id: "clipboard:error", kind: .message, title: "剪贴板搜索失败", subtitle: "\(error)", icon: .symbol("exclamationmark.triangle"))] }
        if cancel.isCancelled { return [] }
        let now = Date()
        // 引擎按分数排：分数按新旧递减，保持最近的在最上面
        return list.enumerated().map { i, c in Self.item(c, score: list.count - i, terms: terms, now: now) }
    }

    public static func item(_ c: ClipItem, score: Int, terms: [String] = [], now: Date = Date()) -> Item {
        let title = Self.title(c)
        var sub: [String] = []
        if c.type == .file, let f = c.paths.first { sub.append(Paths.shorten((f as NSString).deletingLastPathComponent)) }
        if let a = c.appName, !a.isEmpty { sub.append(a) }
        sub.append(ClipText.ago(c.createdAt, now: now))
        return Item(id: "clip:" + c.id, kind: .clipboard, title: title, subtitle: sub.joined(separator: " · "),
                    icon: icon(c), payload: .clipboard(id: c.id), highlights: highlights(title, terms), score: score)
    }

    /// 前 1~3 行，单行显示时用 ⏎ 连起来
    static func title(_ c: ClipItem) -> String {
        let t = c.preview.split(separator: "\n").joined(separator: " ⏎ ")
        return t.isEmpty ? c.type.rawValue : t
    }

    /// 图片用缩略图；文件用文件图标（Actions 靠 .file 图标判断能不能「在访达显示」，别的类型不要用 .file）；其他用类型图标
    static func icon(_ c: ClipItem) -> Icon {
        switch c.type {
        case .image:
            if let t = c.thumbPath, FileManager.default.fileExists(atPath: t) { return .image(t) }
            return .symbol("photo")
        case .file:
            if let f = c.paths.first, FileManager.default.fileExists(atPath: f) { return .file(f) }
            return .symbol("doc")
        case .url:
            return .symbol("link")
        case .text:
            return .symbol("doc.plaintext")
        }
    }

    /// 标题里命中的字（不分大小写，每个词第一次出现的位置）
    static func highlights(_ title: String, _ terms: [String]) -> [Int] {
        let chars = Array(title.lowercased())
        guard chars.count == title.count else { return [] }   // 小写后长度变了（少见字符）就不高亮
        var out = Set<Int>()
        for t in terms {
            let w = Array(t.lowercased())
            guard !w.isEmpty, w.count <= chars.count else { continue }
            for s in 0...(chars.count - w.count) where Array(chars[s..<(s + w.count)]) == w {
                out.formUnion(s..<(s + w.count)); break
            }
        }
        return out.sorted()
    }
}
