import Foundation

/// 取消标记：新按键来了，旧查询在检查点退出。
public final class CancelToken: @unchecked Sendable {
    private var flag = false
    private let lock = NSLock()
    public init() {}
    public func cancel() { lock.lock(); flag = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return flag }
}

/// 数据源。每个数据源只管一种或几种模式。
public protocol Provider: AnyObject, Sendable {
    var modes: Set<Mode> { get }
    /// 返回打过分的条目（score 已含匹配分和类型分，学习分由引擎加）。
    func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item]
    /// 配置变了
    func reload(config: Config)
}

public extension Provider {
    func reload(config: Config) {}
}

/// 把查询分发给各数据源，合并、加学习分、排序。
public final class Engine: @unchecked Sendable {
    public private(set) var config: Config
    public let learner: Learner
    private var providers: [Provider] = []
    private let lock = NSLock()

    public init(config: Config, learner: Learner = Learner()) {
        self.config = config
        self.learner = learner
    }

    public func register(_ p: Provider) {
        lock.lock(); providers.append(p); lock.unlock()
        p.reload(config: config)
    }

    public func provider<T: Provider>(_ type: T.Type) -> T? {
        lock.lock(); defer { lock.unlock() }
        return providers.first { $0 is T } as? T
    }

    public func reload(config: Config) {
        lock.lock(); self.config = config; let ps = providers; lock.unlock()
        for p in ps { p.reload(config: config) }
    }

    public func parse(_ raw: String, forced: Mode? = nil) -> Query {
        QueryParser.parse(raw, config: config, forced: forced)
    }

    public func search(_ q: Query, limit: Int = 50, cancel: CancelToken = CancelToken()) -> [Item] {
        lock.lock(); let ps = providers.filter { $0.modes.contains(q.mode) }; lock.unlock()
        var items: [Item] = []
        // 数据源都很快，按顺序跑；文件索引自己内部并行
        for p in ps {
            if cancel.isCancelled { return [] }
            items += p.search(q, limit: limit, cancel: cancel)
        }
        if cancel.isCancelled { return [] }

        // 学习分：只对能学习的类型
        let learnable = items.filter { Self.learnable($0.kind) }.map(\.id)
        if !learnable.isEmpty {
            let b = learner.bonuses(mode: q.mode, query: q.normalized, ids: learnable)
            for i in items.indices { if let x = b[items[i].id] { items[i].score += x.score; items[i].latched = x.latched } }
        }
        // 排序：置顶 → 分数 → 标题短 → 原顺序
        let indexed = items.enumerated().map { ($0.offset, $0.element) }
        let sorted = indexed.sorted { a, b in
            if a.1.kind == .fallback || b.1.kind == .fallback {
                if a.1.kind != b.1.kind { return b.1.kind == .fallback }
                return a.0 < b.0
            }
            if a.1.latched != b.1.latched { return a.1.latched }
            if a.1.score != b.1.score { return a.1.score > b.1.score }
            if a.1.title.count != b.1.title.count { return a.1.title.count < b.1.title.count }
            return a.0 < b.0
        }.map(\.1)
        var out = Array(sorted.prefix(limit))
        // 没有真正的结果时补回退项
        if !out.contains(where: { $0.kind != .fallback && $0.kind != .message }), q.mode == .apps, !q.text.isEmpty {
            out = fallbacks(for: q) + out.filter { $0.kind == .message }
        }
        return out
    }

    public func record(_ item: Item, query: Query) {
        guard Self.learnable(item.kind) else { return }
        learner.record(mode: query.mode, query: query.normalized, id: item.id)
    }

    static func learnable(_ k: ItemKind) -> Bool {
        switch k {
        case .app, .file, .folder, .repo, .entry, .entryGroup, .command: return true
        default: return false
        }
    }

    func fallbacks(for q: Query) -> [Item] {
        var out: [Item] = []
        for f in config.fallbacks {
            switch f {
            case "files" where config.isEnabled("files"):
                out.append(Item(id: "fallback:files", kind: .fallback, title: "用 \(config.filesPrefix) 搜「\(q.text)」",
                                subtitle: "搜文件、文件夹、仓库", icon: .symbol("doc.text.magnifyingglass"),
                                payload: .route(mode: .files, query: config.filesPrefix + " " + q.text)))
            case "entries" where config.isEnabled("entries"):
                out.append(Item(id: "fallback:entries", kind: .fallback, title: "用 \(config.entriesPrefix) 搜「\(q.text)」",
                                subtitle: "搜自己的条目", icon: .symbol("key"),
                                payload: .route(mode: .entries, query: config.entriesPrefix + " " + q.text)))
            default:
                if let e = config.web.first(where: { $0.prefix == f }) {
                    out.append(Item(id: "fallback:web:\(e.prefix)", kind: .fallback, title: "用\(e.name)搜「\(q.text)」",
                                    subtitle: e.prefix + " " + q.text, icon: .symbol("globe"),
                                    payload: .url(WebProvider.url(e, q.text))))
                }
            }
        }
        return out
    }
}
