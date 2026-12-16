import Foundation
import CCore

/// 读仓库当前分支：读 .git/HEAD，不跑 git。worktree 的 .git 是文件，跟到 gitdir。
public enum GitHead {
    public static func branch(repo: String) -> String? {
        let dotgit = repo + "/.git"
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotgit, isDirectory: &isDir) else { return nil }
        var gitDir = dotgit
        if !isDir.boolValue {
            guard let s = try? String(contentsOfFile: dotgit, encoding: .utf8),
                  let line = s.split(separator: "\n").first, line.hasPrefix("gitdir:") else { return nil }
            var g = line.dropFirst(7).trimmingCharacters(in: .whitespaces)
            if !g.hasPrefix("/") { g = repo + "/" + g }
            gitDir = g
        }
        guard let head = try? String(contentsOfFile: gitDir + "/HEAD", encoding: .utf8) else { return nil }
        let h = head.trimmingCharacters(in: .whitespacesAndNewlines)
        if h.hasPrefix("ref: ") {
            let r = h.dropFirst(5)
            return r.hasPrefix("refs/heads/") ? String(r.dropFirst(11)) : String(r)
        }
        return h.isEmpty ? nil : String(h.prefix(7))
    }
}

/// 类型过滤：:dir 只要文件夹；:img 等类型组按配置展开；不带冒号的是扩展名（.doc 就只是 doc）。
struct FileTypeFilter {
    var wantDir = false
    var exts = Set<UInt64>()      // 扩展名打包成 u64（≤ 8 字节）
    var longExts = Set<String>()  // 更长的扩展名
    var isEmpty: Bool { !wantDir && exts.isEmpty && longExts.isEmpty }

    init(_ types: [String], groups: [String: [String]]) {
        for t in types {
            let list: [String]
            if t.hasPrefix(":") {
                let n = String(t.dropFirst())
                if n == "dir" { wantDir = true; continue }
                list = groups[n] ?? []
            } else { list = [t] }
            for e in list.map({ $0.lowercased() }) {
                if let k = Self.key(Array(e.utf8)[...]) { exts.insert(k) } else { longExts.insert(e) }
            }
        }
    }

    static func key(_ b: ArraySlice<UInt8>) -> UInt64? {
        guard !b.isEmpty, b.count <= 8 else { return nil }
        var k: UInt64 = 0
        for c in b { k = (k << 8) | UInt64(c) }
        return k
    }

    func pass(_ s: FileStore, _ i: Int) -> Bool {
        let f = s.flags[i]
        if wantDir && f & FileFlag.dir != 0 && f & FileFlag.package == 0 { return true }
        if exts.isEmpty && longExts.isEmpty { return false }
        let r = s.nameRange(i)
        // 最后一个点后面是扩展名；点在开头（.env）不算
        var dot = -1
        var j = r.upperBound - 1
        while j > r.lowerBound { if s.folded[j] == 46 { dot = j; break }; j -= 1 }
        guard dot > r.lowerBound else { return false }
        let ext = s.folded[(dot + 1)..<r.upperBound]
        if let k = Self.key(ext) { return exts.contains(k) }
        return !longExts.isEmpty && longExts.contains(String(decoding: ext, as: UTF8.self))
    }
}

/// fd：文件、文件夹、仓库（design §4.4、§5.5）。
public final class FilesProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.files]
    public let index: FileIndex
    private var groups: [String: [String]] = Config().types
    private let lock = NSLock()

    static let topK = 100
    static let fuzzyK = 60
    static let substrBonus = 6000
    static let repoBonus = 1500
    static let hiddenPenalty = 1000
    static let recentCount = 20
    /// 多个词：命中名字的词越多越靠前（只命中路径的排后面）
    static let nameHitLayer = 1 << 20
    /// 在词首命中（review 在 15-review-x 里，而不是 preview 里）
    static let wordBonus = 2000

    public init(index: FileIndex = FileIndex()) { self.index = index }

    public func reload(config: Config) {
        lock.lock(); groups = config.types; lock.unlock()
        index.update(config: config)
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        guard index.isReady else {
            if index.isScanning { return [Item(id: "files:scanning", kind: .message, title: "文件索引还在建，稍等几秒", icon: .symbol("hourglass"))] }
            return []
        }
        let terms = q.terms.map { $0.precomposedStringWithCanonicalMapping }
        lock.lock(); let g = groups; lock.unlock()
        let filter = FileTypeFilter(q.types, groups: g)
        if !q.scopes.isEmpty {
            return index.read { s in scoped(s, scopes: q.scopes, direct: q.directScopes, terms: terms, filter: filter, limit: limit, cancel: cancel) }
        }
        if terms.isEmpty { return q.types.isEmpty ? recent(limit: min(limit, Self.recentCount)) : [] }
        // 单个字符不出结果
        if terms.count == 1 && terms[0].count < 2 { return [] }
        return index.read { s in rank(s, terms: terms, filter: filter, limit: limit, cancel: cancel) }
    }

    // MARK: 扫描

    static let skipMask = FileFlag.deleted | FileFlag.root

    static func fold(_ s: String) -> [UInt8] { s.utf8.map { ($0 >= 65 && $0 <= 90) ? $0 + 32 : $0 } }

    /// 分块并行跑子串查找，返回 (下标, 档位)，按下标升序
    static func substr(_ s: FileStore, _ needle: [UInt8], needMask: UInt8) -> (ids: [UInt32], tiers: [UInt8]) {
        let n = s.count
        let chunks = max(1, min(16, n / 32768))
        let per = (n + chunks - 1) / chunks
        let qbag = needle.withUnsafeBufferPointer { sou_bag($0.baseAddress, $0.count) }
        var outIds = [[UInt32]](repeating: [], count: chunks)
        var outTiers = [[UInt8]](repeating: [], count: chunks)
        let resLock = NSLock()
        s.folded.withUnsafeBufferPointer { fb in
            s.nameOff.withUnsafeBufferPointer { ob in
                s.bag.withUnsafeBufferPointer { bb in
                    s.flags.withUnsafeBufferPointer { flb in
                        needle.withUnsafeBufferPointer { nb in
                            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                                let b = c * per, e = min(n, b + per)
                                guard b < e else { return }
                                let cap = e - b
                                let ids = UnsafeMutablePointer<UInt32>.allocate(capacity: cap)
                                let tiers = UnsafeMutablePointer<UInt8>.allocate(capacity: cap)
                                defer { ids.deallocate(); tiers.deallocate() }
                                let k = sou_find_substr(fb.baseAddress, ob.baseAddress, bb.baseAddress, flb.baseAddress,
                                                        UInt32(b), UInt32(e), skipMask, needMask, nb.baseAddress, nb.count, qbag,
                                                        ids, tiers, cap)
                                let a1 = Array(UnsafeBufferPointer(start: ids, count: k))
                                let a2 = Array(UnsafeBufferPointer(start: tiers, count: k))
                                resLock.lock(); outIds[c] = a1; outTiers[c] = a2; resLock.unlock()
                            }
                        }
                    }
                }
            }
        }
        return (outIds.flatMap { $0 }, outTiers.flatMap { $0 })
    }

    /// 分块并行跑子序列预筛，每块最多 capPerChunk 条
    static func subseq(_ s: FileStore, _ needle: [UInt8], needMask: UInt8, capPerChunk: Int) -> [UInt32] {
        let n = s.count
        let chunks = max(1, min(16, n / 32768))
        let per = (n + chunks - 1) / chunks
        let qbag = needle.withUnsafeBufferPointer { sou_bag($0.baseAddress, $0.count) }
        var outIds = [[UInt32]](repeating: [], count: chunks)
        let resLock = NSLock()
        s.folded.withUnsafeBufferPointer { fb in
            s.nameOff.withUnsafeBufferPointer { ob in
                s.bag.withUnsafeBufferPointer { bb in
                    s.flags.withUnsafeBufferPointer { flb in
                        needle.withUnsafeBufferPointer { nb in
                            DispatchQueue.concurrentPerform(iterations: chunks) { c in
                                let b = c * per, e = min(n, b + per)
                                guard b < e else { return }
                                let ids = UnsafeMutablePointer<UInt32>.allocate(capacity: capPerChunk)
                                defer { ids.deallocate() }
                                let k = sou_find_subseq(fb.baseAddress, ob.baseAddress, bb.baseAddress, flb.baseAddress,
                                                        UInt32(b), UInt32(e), skipMask, needMask, nb.baseAddress, nb.count, qbag,
                                                        ids, capPerChunk)
                                let a = Array(UnsafeBufferPointer(start: ids, count: k))
                                resLock.lock(); outIds[c] = a; resLock.unlock()
                            }
                        }
                    }
                }
            }
        }
        return outIds.flatMap { $0 }
    }

    /// 只保留分最高的 k 个（小顶堆）
    struct TopK {
        let k: Int
        var items: [(key: Int, id: UInt32, substr: Bool, extra: Int)] = []
        var minKey: Int { items.count < k ? Int.min : items[0].key }
        init(_ k: Int) { self.k = k; items.reserveCapacity(k + 1) }
        mutating func add(_ key: Int, _ id: UInt32, _ substr: Bool, extra: Int = 0) {
            if items.count < k {
                items.append((key, id, substr, extra))
                var c = items.count - 1
                while c > 0 { let p = (c - 1) / 2; if items[p].key <= items[c].key { break }; items.swapAt(p, c); c = p }
                return
            }
            guard key > items[0].key else { return }
            items[0] = (key, id, substr, extra)
            var p = 0
            while true {
                let l = 2 * p + 1, r = l + 1
                var m = p
                if l < items.count && items[l].key < items[m].key { m = l }
                if r < items.count && items[r].key < items[m].key { m = r }
                if m == p { break }
                items.swapAt(p, m); p = m
            }
        }
        var sorted: [(key: Int, id: UInt32, substr: Bool, extra: Int)] { items.sorted { $0.key > $1.key } }
    }

    /// 隐藏项（名字以 . 开头，或在 . 开头的文件夹里）排在所有正常结果后面：比任何档位和加分都大
    static let hiddenSink = 1 << 40

    /// 打的词以 . 开头、或范围里写了隐藏文件夹（.tmp/、~/.kiro/）时，隐藏项不往后排
    static func wantsHidden(terms: [String], scopes: [String]) -> Bool {
        terms.contains { $0.hasPrefix(".") } || scopes.contains { $0.hasPrefix(".") || $0.contains("/.") }
    }

    /// 预选用的加减分：仓库排在所有档位前面，隐藏的沉底
    static func adjust(_ f: UInt8, hiddenOK: Bool = false) -> Int {
        var a = 0
        if f & FileFlag.repo != 0 { a += 4_000_000 }
        if f & FileFlag.hidden != 0 { a -= hiddenOK ? hiddenPenalty : hiddenSink }
        return a
    }

    /// 细排的加减分：名字子串命中的仓库排在普通文件、文件夹前面（加一整层）
    static func finalAdjust(_ f: UInt8, substr: Bool, hiddenOK: Bool = false) -> Int {
        var a = 0
        if f & FileFlag.repo != 0 { a += substr ? Ranker.exactBase : repoBonus }
        if f & FileFlag.hidden != 0 { a -= hiddenOK ? hiddenPenalty : hiddenSink }
        return a
    }

    // MARK: 范围（fd myapp/ .py）

    /// 每个范围词各命中几个文件夹（底栏显示「在 3 个 myapp 里搜」）
    public func scopeCounts(_ scopes: [String], direct: [Bool] = []) -> [Int] {
        guard index.isReady else { return [] }
        return index.read { s in Self.resolveScopes(s, scopes, direct: direct).counts }
    }

    /// 几个范围词一个套一个：后面的词只认前面范围里的文件夹。返回能搜的条目和每个词命中几个文件夹（0 就停）
    /// direct[k] 为 true：第 k 个范围是固定路径，只认它直接下一层，文件夹名也不退到「名字里带」
    static func resolveScopes(_ s: FileStore, _ scopes: [String], direct: [Bool] = []) -> (allow: [Bool], counts: [Int], last: [UInt32]) {
        let n = s.count
        var allow = [Bool](repeating: true, count: n)
        var counts: [Int] = []
        var last: [UInt32] = []
        for (k, sc) in scopes.enumerated() {
            let isDirect = k < direct.count && direct[k]
            var dirs = scopeDirs(s, sc, exactOnly: isDirect).filter { allow[Int($0)] }
            // 没写隐藏文件夹时，有正常的就不要隐藏的（~/.kiro 快照里的同名副本）
            if !wantsHidden(terms: [], scopes: [sc]) {
                let visible = dirs.filter { s.flags[Int($0)] & FileFlag.hidden == 0 }
                if !visible.isEmpty { dirs = visible }
            }
            counts.append(dirs.count)
            if dirs.isEmpty { return ([], counts, []) }
            last = dirs
            var isScope = [Bool](repeating: false, count: n)
            for d in dirs { isScope[Int(d)] = true }
            // parent[i] < i，从前往后一遍就能算出「在不在某个范围文件夹下面」
            var under = [Bool](repeating: false, count: n)
            for i in 0..<n {
                let p = s.parent[i]
                if p != FileStore.none { under[i] = isScope[Int(p)] || (!isDirect && under[Int(p)]) }
            }
            for i in 0..<n where !under[i] { allow[i] = false }
        }
        return (allow, counts, last)
    }

    /// 范围词 -> 文件夹下标。
    /// ~/、/ 开头：就是这个路径。否则按段对：最后一段名字完全一样（不分大小写），前面的段对上它的上级；
    /// 一个完全一样的都没有，才退到「最后一段名字里带这个词」。
    static func scopeDirs(_ s: FileStore, _ scope: String, exactOnly: Bool = false) -> [UInt32] {
        var t = scope
        while t.count > 1 && t.hasSuffix("/") { t.removeLast() }
        if t.hasPrefix("/") || t.hasPrefix("~") {
            guard let r = s.resolve(Paths.expand(t)), r.rest.isEmpty, s.flags[Int(r.idx)] & FileFlag.dir != 0 else { return [] }
            return [r.idx]
        }
        let segs = t.split(separator: "/").map { fold(String($0).precomposedStringWithCanonicalMapping) }
        guard let last = segs.last, !last.isEmpty else { return [] }
        let ups = Array(segs.dropLast().reversed())
        func upsMatch(_ i: Int) -> Bool {
            var j = i
            for u in ups {
                let p = s.parent[j]
                guard p != FileStore.none, s.flags[Int(p)] & FileFlag.root == 0 else { return false }
                j = Int(p)
                guard s.folded[s.nameRange(j)].elementsEqual(u) else { return false }
            }
            return true
        }
        let skip = skipMask
        var exact: [UInt32] = []
        for i in 0..<s.count where s.flags[i] & FileFlag.dir != 0 && s.flags[i] & skip == 0 {
            if s.folded[s.nameRange(i)].elementsEqual(last), upsMatch(i) { exact.append(UInt32(i)) }
        }
        if !exact.isEmpty || exactOnly { return exact }
        let (ids, _) = substr(s, last, needMask: FileFlag.dir)
        return ids.filter { upsMatch(Int($0)) }
    }

    /// 在范围里搜。几个范围词都要满足；没有名字词时最近改过的排前面
    func scoped(_ s: FileStore, scopes: [String], direct: [Bool] = [], terms: [String], filter: FileTypeFilter, limit: Int, cancel: CancelToken) -> [Item] {
        let n = s.count
        let (allow, counts, last) = Self.resolveScopes(s, scopes, direct: direct)
        if let k = counts.firstIndex(of: 0) {
            let sc = scopes[k]
            let name = sc.hasPrefix("/") || sc.hasPrefix("~") ? sc : String(sc.dropLast())
            let title = k == 0 ? "没找到叫「\(name)」的文件夹" : "这里面没有叫「\(name)」的文件夹"
            return [Item(id: "files:noscope", kind: .message, title: title, icon: .symbol("questionmark.folder"))]
        }
        if cancel.isCancelled { return [] }
        let hiddenOK = Self.wantsHidden(terms: terms, scopes: scopes)
        if !terms.isEmpty {
            // 有范围时单个字也搜：范围已经把条目缩小了
            return rank(s, terms: terms, filter: filter, limit: limit, cancel: cancel, allow: allow, hiddenOK: hiddenOK)
        }
        // 只写了文件夹（照访达）：对上一个就列它下面这一层；对上好几个就列这几个文件夹，选一个 Tab 进去
        if filter.isEmpty {
            if last.count > 1 { return Self.ordered(s, last.map(Int.init), limit: limit) }
            let dir = last[0]
            var kids: [Int] = []
            for i in 0..<n where s.parent[i] == dir && s.flags[i] & Self.skipMask == 0 { kids.append(i) }
            return Self.ordered(s, kids, limit: limit)
        }
        // 只有范围（和类型）：最近改过的在前；没写类型时不列文件夹
        var top = TopK(limit)
        let wantDir = filter.wantDir && filter.exts.isEmpty && filter.longExts.isEmpty
        for i in 0..<n where allow[i] && s.flags[i] & Self.skipMask == 0 {
            let isDir = s.flags[i] & FileFlag.dir != 0 && s.flags[i] & FileFlag.package == 0
            if filter.isEmpty { if isDir { continue } } else if !filter.pass(s, i) { continue }
            if wantDir && !isDir { continue }
            let m = Int(s.mtime[i])
            if top.items.count < limit || m > top.minKey { top.add(m, UInt32(i), false) }
        }
        return top.sorted.map { c in
            let i = Int(c.id)
            var it = Self.item(s, i, path: s.path(i), name: s.name(i))
            it.score = c.key
            return it
        }
    }

    /// 照访达排：正常的在前、隐藏的在后；文件夹在前；再按名字
    static func ordered(_ s: FileStore, _ ids: [Int], limit: Int) -> [Item] {
        func isDir(_ i: Int) -> Bool { s.flags[i] & FileFlag.dir != 0 && s.flags[i] & FileFlag.package == 0 }
        func hidden(_ i: Int) -> Bool { s.flags[i] & FileFlag.hidden != 0 }
        let sorted = ids.sorted { a, b in
            if hidden(a) != hidden(b) { return !hidden(a) }
            if isDir(a) != isDir(b) { return isDir(a) }
            return s.name(a).localizedStandardCompare(s.name(b)) == .orderedAscending
        }
        return sorted.prefix(limit).enumerated().map { k, i in
            var it = item(s, i, path: s.path(i), name: s.name(i))
            if it.kind == .repo, let b = GitHead.branch(repo: s.path(i)) { it.subtitle += " · ⎇ " + b; it.accessory = b }
            it.score = Ranker.exactBase * 8 - k   // 保持这个顺序
            return it
        }
    }

    func rank(_ s: FileStore, terms: [String], filter: FileTypeFilter, limit: Int, cancel: CancelToken, allow: [Bool]? = nil, hiddenOK: Bool? = nil) -> [Item] {
        let hiddenOK = hiddenOK ?? Self.wantsHidden(terms: terms, scopes: [])
        let needMask: UInt8 = (filter.wantDir && filter.exts.isEmpty && filter.longExts.isEmpty) ? FileFlag.dir : 0
        let needles = terms.map(Self.fold)
        var top = TopK(Self.topK)
        var passing = 0
        var nameHitIds = Set<UInt32>()

        if terms.count == 1 {
            let (ids, tiers) = Self.substr(s, needles[0], needMask: needMask)
            if cancel.isCancelled { return [] }
            for (k, id) in ids.enumerated() {
                let i = Int(id)
                if let allow, !allow[i] { continue }
                if !filter.isEmpty && !filter.pass(s, i) { continue }
                passing += 1
                let len = Int(s.nameOff[i + 1] - s.nameOff[i])
                top.add(Int(tiers[k]) * 1_000_000 + Self.adjust(s.flags[i], hiddenOK: hiddenOK) - len * 4, id, true,
                        extra: tiers[k] >= 1 ? Self.wordBonus : 0)
                if passing <= 50 { nameHitIds.insert(id) }
            }
            // 子串不够 50 条再模糊
            if passing < 50 {
                var fuzzy = TopK(Self.fuzzyK)
                for id in Self.subseq(s, needles[0], needMask: needMask, capPerChunk: 2000) where !nameHitIds.contains(id) {
                    let i = Int(id)
                    if let allow, !allow[i] { continue }
                    if !filter.isEmpty && !filter.pass(s, i) { continue }
                    let len = Int(s.nameOff[i + 1] - s.nameOff[i])
                    fuzzy.add(Self.adjust(s.flags[i], hiddenOK: hiddenOK) - len * 4, id, false)
                }
                for x in fuzzy.items { top.items.append(x) }
            }
        } else {
            // 多个词：每个词都要命中名字或所在路径，至少一个命中名字
            let n = s.count
            var hitTier = [[Int8]](repeating: [], count: terms.count)
            var lists: [[UInt32]] = []
            for (k, nd) in needles.enumerated() {
                let (ids, tiers) = Self.substr(s, nd, needMask: 0)
                var arr = [Int8](repeating: -1, count: n)
                for (j, id) in ids.enumerated() { arr[Int(id)] = Int8(tiers[j]) }
                hitTier[k] = arr
                lists.append(ids)
                if cancel.isCancelled { return [] }
            }
            var dirMemo = [[UInt32: Bool]](repeating: [:], count: terms.count)
            var pathCache: [UInt32: [UInt8]] = [:]
            func dirHas(_ k: Int, _ d: UInt32) -> Bool {
                if let v = dirMemo[k][d] { return v }
                let p: [UInt8]
                if let c = pathCache[d] { p = c } else { p = Self.relFoldedPath(s, Int(d)); pathCache[d] = p }
                let v = Self.contains(p, needles[k])
                dirMemo[k][d] = v
                return v
            }
            var seen = [Bool](repeating: false, count: n)
            for list in lists {
                for id in list {
                    let i = Int(id)
                    if seen[i] { continue }
                    seen[i] = true
                    if let allow, !allow[i] { continue }
                    if needMask != 0 && s.flags[i] & needMask == 0 { continue }
                    if !filter.isEmpty && !filter.pass(s, i) { continue }
                    var key = 0, ok = true, hits = 0, words = 0
                    for k in 0..<terms.count {
                        let t = hitTier[k][i]
                        if t >= 0 { key += (Int(t) + 1) * 1_000_000; hits += 1; if t >= 1 { words += 1 }; continue }
                        let p = s.parent[i]
                        if p == FileStore.none || !dirHas(k, p) { ok = false; break }
                    }
                    guard ok else { continue }
                    let len = Int(s.nameOff[i + 1] - s.nameOff[i])
                    top.add(hits * 10_000_000 + key + Self.adjust(s.flags[i], hiddenOK: hiddenOK) - len * 4, id, true,
                            extra: hits * Self.nameHitLayer + words * Self.wordBonus)
                }
                if cancel.isCancelled { return [] }
            }
        }
        if cancel.isCancelled { return [] }

        // 前 K 个用 Ranker 细排，算高亮
        var out: [Item] = []
        for c in top.sorted {
            let i = Int(c.id)
            let name = s.name(i)
            let path = s.path(i)
            let cand = Candidate(names: [name], path: terms.count > 1 ? Paths.shorten(path) : nil, pinyin: false)
            guard let r = Ranker.score(terms, cand) else { continue }
            var it = Self.item(s, i, path: path, name: name)
            it.score = r.score + (c.substr ? Self.substrBonus : 0) + Self.finalAdjust(s.flags[i], substr: c.substr, hiddenOK: hiddenOK)
            it.score += c.extra
            it.highlights = r.highlights
            out.append(it)
        }
        out.sort { $0.score > $1.score }
        // 显示前确认还在（刚删的不出）
        var final: [Item] = []
        for it in out {
            if final.count >= limit { break }
            var st = stat()
            if case .path(let p) = it.payload, lstat(p, &st) != 0 { continue }
            if it.kind == .repo, case .path(let p) = it.payload, let b = GitHead.branch(repo: p) {
                var x = it; x.subtitle += " · ⎇ " + b; x.accessory = b; final.append(x)
            } else { final.append(it) }
        }
        return final
    }

    /// 根下面的小写路径（不含根本身），多词查询查路径用
    static func relFoldedPath(_ s: FileStore, _ i: Int) -> [UInt8] {
        var parts: [ArraySlice<UInt8>] = []
        var j = i
        while s.flags[j] & FileFlag.root == 0 && s.parent[j] != FileStore.none {
            parts.append(s.folded[s.nameRange(j)])
            j = Int(s.parent[j])
        }
        var out: [UInt8] = []
        for (k, p) in parts.reversed().enumerated() { if k > 0 { out.append(47) }; out.append(contentsOf: p) }
        return out
    }

    static func contains(_ hay: [UInt8], _ needle: [UInt8]) -> Bool {
        guard !needle.isEmpty, hay.count >= needle.count else { return false }
        return hay.withUnsafeBytes { h in needle.withUnsafeBytes { n in memmem(h.baseAddress, h.count, n.baseAddress, n.count) != nil } }
    }

    static func item(_ s: FileStore, _ i: Int, path: String, name: String) -> Item {
        let f = s.flags[i]
        let isDir = f & FileFlag.dir != 0 && f & FileFlag.package == 0
        let kind: ItemKind = isDir ? (f & FileFlag.repo != 0 ? .repo : .folder) : .file
        return Item(id: "file:" + path, kind: kind, title: name,
                    subtitle: Paths.shorten((path as NSString).deletingLastPathComponent),
                    icon: .file(path), payload: .path(path))
    }

    /// 空查询：最近修改的文件（不含隐藏、文件夹）
    func recent(limit: Int) -> [Item] {
        index.read { s in
            var top = TopK(limit)
            let skip = Self.skipMask | FileFlag.hidden | FileFlag.dir
            for i in 0..<s.count where s.flags[i] & skip == 0 {
                let m = Int(s.mtime[i])
                if m > top.minKey || top.items.count < limit { top.add(m, UInt32(i), false) }
            }
            return top.sorted.map { c in
                let i = Int(c.id)
                var it = Self.item(s, i, path: s.path(i), name: s.name(i))
                it.score = c.key
                return it
            }
        }
    }
}
