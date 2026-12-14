import Foundation
import CoreServices

/// app 列表：扫固定目录（不用 mdfind，那样会多出一堆 helper）。
/// 中文名取 Spotlight 的 kMDItemDisplayName（拿得到「微信」），英文名取包名。
public final class AppsProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.apps]

    struct App { let path: String; let title: String; let candidate: Candidate; let english: String }

    private var apps: [App] = []
    private var dirs: [String] = []
    private var aliases: [String: [String]] = [:]   // app 路径 -> 别名
    private var lastScan = Date.distantPast
    private var scanning = false
    private let lock = NSLock()

    public init() {}

    public func reload(config: Config) {
        lock.lock()
        dirs = config.appDirs.map(Paths.expand)
        var a: [String: [String]] = [:]
        for (alias, target) in config.aliases where target.hasPrefix("app:") {
            a[String(target.dropFirst(4)), default: []].append(alias)
        }
        aliases = a
        lock.unlock()
        scan()
    }

    /// 同步扫描（约 20 ms）。
    public func scan() {
        lock.lock(); let ds = dirs; let al = aliases; lock.unlock()
        var seen = Set<String>()
        var found: [App] = []
        let fm = FileManager.default
        for d in ds {
            guard let names = try? fm.contentsOfDirectory(atPath: d) else { continue }
            for n in names where n.hasSuffix(".app") {
                let p = (d as NSString).appendingPathComponent(n)
                let real = (p as NSString).resolvingSymlinksInPath
                guard !seen.contains(real) else { continue }
                seen.insert(real)
                let english = String(n.dropLast(4))
                let display = Self.displayName(p) ?? english
                var names = [display]
                if display != english { names.append(english) }
                if let bn = Bundle(path: p)?.infoDictionary?["CFBundleName"] as? String, !names.contains(bn) { names.append(bn) }
                found.append(App(path: p, title: display, candidate: Candidate(names: names, aliases: al[p] ?? []), english: english))
            }
        }
        lock.lock(); apps = found; lastScan = Date(); lock.unlock()
    }

    static func displayName(_ path: String) -> String? {
        if let item = MDItemCreate(kCFAllocatorDefault, path as CFString),
           let v = MDItemCopyAttribute(item, kMDItemDisplayName) as? String, !v.isEmpty {
            return v.hasSuffix(".app") ? String(v.dropLast(4)) : v
        }
        if let b = Bundle(path: path), let loc = b.localizedInfoDictionary?["CFBundleDisplayName"] as? String { return loc }
        return nil
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        lock.lock()
        let list = apps
        let stale = Date().timeIntervalSince(lastScan) > 60 && !scanning
        if stale { scanning = true }
        lock.unlock()
        if stale {
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.scan()
                self?.lock.lock(); self?.scanning = false; self?.lock.unlock()
            }
        }
        guard !q.terms.isEmpty else { return [] }
        var out: [Item] = []
        for a in list {
            guard let s = Ranker.score(q.terms, a.candidate) else { continue }
            out.append(Item(id: "app:" + a.path, kind: .app, title: a.title,
                            subtitle: Paths.shorten(a.path), icon: .file(a.path), payload: .path(a.path),
                            highlights: s.highlights, score: s.score + 300))
        }
        return out
    }
}
