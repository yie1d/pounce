import Foundation

/// 越用越靠前。两本账：
/// 1. 全局常用度：每项一个时间戳，Raycast useFrecencySorting 的公式，半衰期 10 天。
/// 2. 查询绑定：在某个模式下打某个查询时选了哪项。同一查询下分数 ≥ 1.8（约选过 2 次）且是最高的那项就置顶（Alfred latching）。
public final class Learner: @unchecked Sendable {
    public static let halfLife: Double = 10 * 86400
    public static let latchThreshold = 1.8

    struct Store: Codable {
        var global: [String: Double] = [:]
        var byQuery: [String: [String: Double]] = [:]   // "mode\tquery" -> id -> t
    }

    private var store = Store()
    private let lock = NSLock()
    private let file: String?
    private var dirty = false

    public init(file: String? = Paths.dataDir + "/learn.json") {
        self.file = file
        if let file, let data = FileManager.default.contents(atPath: file),
           let s = try? JSONDecoder().decode(Store.self, from: data) {
            store = s
        }
        prune()
    }

    static func now() -> Double { Date().timeIntervalSince1970 }
    static func value(_ t: Double, _ now: Double) -> Double { pow(2, (t - now) / halfLife) }
    static func bump(_ t: Double?, _ now: Double) -> Double {
        let cur = t.map { value($0, now) } ?? 0
        return now + halfLife * log2(cur + 1)
    }
    static func qkey(_ mode: Mode, _ q: String) -> String { mode.rawValue + "\t" + q }

    /// 选中一项后调用。query 是规范化后的查询串。
    public func record(mode: Mode, query: String, id: String) {
        let now = Self.now()
        lock.lock()
        store.global[id] = Self.bump(store.global[id], now)
        if !query.isEmpty {
            let k = Self.qkey(mode, query)
            var m = store.byQuery[k] ?? [:]
            m[id] = Self.bump(m[id], now)
            store.byQuery[k] = m
        }
        dirty = true
        lock.unlock()
        save()
    }

    public struct Bonus { public var score: Int; public var latched: Bool }

    /// 某个查询下一组 id 的加分。一次算完，避免每项都扫前缀。
    public func bonuses(mode: Mode, query: String, ids: [String]) -> [String: Bonus] {
        let now = Self.now()
        lock.lock(); defer { lock.unlock() }
        let k = Self.qkey(mode, query)
        let exact = query.isEmpty ? [:] : (store.byQuery[k] ?? [:])
        // 以当前查询为前缀的更长查询，按一半算
        var longer: [String: Double] = [:]
        if !query.isEmpty {
            for (qk, m) in store.byQuery where qk.count > k.count && qk.hasPrefix(k) {
                for (id, t) in m { longer[id, default: 0] += Self.value(t, now) * 0.5 }
            }
        }
        var topID: String?, topV = 0.0
        for (id, t) in exact { let v = Self.value(t, now); if v > topV { topV = v; topID = id } }
        var out: [String: Bonus] = [:]
        for id in ids {
            let g = store.global[id].map { Self.value($0, now) } ?? 0
            let e = exact[id].map { Self.value($0, now) } ?? 0
            let l = longer[id] ?? 0
            if g == 0 && e == 0 && l == 0 { continue }
            let s = 40 * log2(1 + g) + 200 * log2(1 + e + l)
            out[id] = Bonus(score: Int(s), latched: id == topID && e >= Self.latchThreshold)
        }
        return out
    }

    /// 清掉某项的所有记录（操作列表里的「重置排名」）。
    public func reset(id: String) {
        lock.lock()
        store.global[id] = nil
        for k in store.byQuery.keys { store.byQuery[k]?[id] = nil }
        dirty = true
        lock.unlock()
        save()
    }

    public func resetAll() {
        lock.lock(); store = Store(); dirty = true; lock.unlock(); save()
    }

    func prune() {
        let now = Self.now()
        lock.lock(); defer { lock.unlock() }
        store.global = store.global.filter { Self.value($0.value, now) >= 0.05 }
        for (k, m) in store.byQuery {
            let f = m.filter { Self.value($0.value, now) >= 0.05 }
            store.byQuery[k] = f.isEmpty ? nil : f
        }
    }

    public func save() {
        guard let file else { return }
        lock.lock()
        guard dirty, let data = try? JSONEncoder().encode(store) else { lock.unlock(); return }
        dirty = false
        lock.unlock()
        Paths.ensure((file as NSString).deletingLastPathComponent)
        let tmp = file + ".tmp"
        if FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) {
            _ = try? FileManager.default.replaceItemAt(URL(fileURLWithPath: file), withItemAt: URL(fileURLWithPath: tmp))
            if !FileManager.default.fileExists(atPath: file) { try? FileManager.default.moveItem(atPath: tmp, toPath: file) }
        }
    }
}
