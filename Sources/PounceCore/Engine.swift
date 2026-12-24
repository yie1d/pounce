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

    /// 没搜到 app 时底下给的几项。命令是网页搜索就直接打开网址，别的就把命令填进输入框接着搜
    func fallbacks(for q: Query) -> [Item] {
        config.fallbacks.enumerated().compactMap { i, f in
            let text = f.command(q.text)
            let parsed = QueryParser.parse(text, config: config)
            guard config.isEnabled(Self.feature(parsed.mode)) else { return nil }
            let title = "\(f.name)「\(q.text)」"
            if parsed.mode == .web, let e = config.web.first(where: { text.hasPrefix($0.prefix + " ") }) {
                return Item(id: "fallback:\(i)", kind: .fallback, title: title, subtitle: text, icon: .symbol("globe"),
                            payload: .url(WebProvider.url(e, parsed.text)))
            }
            return Item(id: "fallback:\(i)", kind: .fallback, title: title, subtitle: text, icon: .symbol(Self.symbol(parsed.mode)),
                        payload: .route(mode: parsed.mode, query: text))
        }
    }

    static func feature(_ m: Mode) -> String {
        switch m {
        case .apps: return "apps"
        case .files, .browse: return "files"
        case .entries: return "entries"
        case .clipboard: return "clipboard"
        case .web: return "web"
        case .shell: return "shell"
        case .process: return "process"
        }
    }

    static func symbol(_ m: Mode) -> String {
        switch m {
        case .files, .browse: return "doc.text.magnifyingglass"
        case .entries: return "key"
        case .shell: return "terminal"
        case .process: return "network"
        case .clipboard: return "doc.on.clipboard"
        case .web: return "globe"
        case .apps: return "magnifyingglass"
        }
    }
}
