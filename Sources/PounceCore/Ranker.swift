import Foundation

/// 一个候选的可匹配字段，预先准备好，按查询反复打分。
public struct Candidate: Sendable {
    public var names: [Matcher.Prepared]          // 主字段：显示名、英文名、条目路径等
    public var aliases: [String]                  // 别名（小写）
    public var pinyin: [(key: Matcher.Prepared, map: [Int], owner: Int)]
    public var path: Matcher.Prepared?            // 只有文件类有
    /// 条目路径的段：每段在 names[0] 里的 [start, end)
    public var segments: [Range<Int>]

    public init(names: [String], aliases: [String] = [], path: String? = nil, segmentSeparator: Character? = nil, pinyin: Bool = true) {
        self.names = names.map { Matcher.Prepared($0) }
        self.aliases = aliases.map { $0.lowercased() }
        self.path = path.map { Matcher.Prepared($0) }
        var py: [(Matcher.Prepared, [Int], Int)] = []
        if pinyin {
            for (o, n) in names.enumerated() {
                for k in PinyinTable.shared.keys(for: n) { py.append((Matcher.Prepared(k.text), k.map, o)) }
            }
        }
        self.pinyin = py.map { (key: $0.0, map: $0.1, owner: $0.2) }
        var segs: [Range<Int>] = []
        if let sep = segmentSeparator, let first = names.first {
            var start = 0
            for (i, c) in first.enumerated() where c == sep { if i > start { segs.append(start..<i) }; start = i + 1 }
            if first.count > start { segs.append(start..<first.count) }
        }
        segments = segs
    }
}

public enum Ranker {
    public static let exactBase = 1 << 18
    public static let prefixBase = 1 << 17
    public static let nameBase = 1 << 16

    public struct Scored: Sendable {
        public var score: Int
        public var highlights: [Int]   // names[0] 上的下标（显示标题用 titleOffset 换算）
        public var nameIndex: Int
    }

    /// 一个词对一个候选打分。nil 表示不命中。
    static func atom(_ term: String, _ c: Candidate, usePath: Bool) -> Scored? {
        let lt = term.lowercased()
        var best: Scored?
        func take(_ s: Scored) { if best == nil || s.score > best!.score { best = s } }

        for a in c.aliases {
            if a == lt { return Scored(score: exactBase + 1000, highlights: [], nameIndex: 0) }
            if a.hasPrefix(lt) { take(Scored(score: prefixBase + 500, highlights: [], nameIndex: 0)) }
        }
        for (ni, name) in c.names.enumerated() {
            guard let r = Matcher.match(term, name) else { continue }
            var base = nameBase
            if r.isExact { base = exactBase }
            else if r.isPrefix { base = prefixBase + 100 * term.count / max(1, name.original.count) }
            let seg = ni == 0 ? segmentBonus(r.positions, c.segments) : 0
            take(Scored(score: base + r.score + seg - ni, highlights: r.positions, nameIndex: ni))
        }
        if term == lt {   // 有大写就不匹配拼音
            for p in c.pinyin {
                guard let r = Matcher.match(term, p.key) else { continue }
                let base = r.isPrefix ? prefixBase : nameBase
                let hl = Array(Set(r.positions.compactMap { $0 < p.map.count ? p.map[$0] : nil }.filter { $0 >= 0 })).sorted()
                take(Scored(score: base + r.score - 2, highlights: hl, nameIndex: p.owner))
            }
        }
        if usePath || best == nil, let path = c.path, let r = Matcher.match(term, path) {
            // 只命中路径：没有底分，永远排在名字命中之后
            take(Scored(score: r.score, highlights: [], nameIndex: -1))
        }
        return best
    }

    /// 整个段都被命中 +30，命中段首 +5
    static func segmentBonus(_ pos: [Int], _ segs: [Range<Int>]) -> Int {
        guard !segs.isEmpty else { return 0 }
        var b = 0
        for s in segs {
            let hit = pos.filter { s.contains($0) }.count
            if hit == 0 { continue }
            if hit == s.count { b += 30 } else if pos.contains(s.lowerBound) { b += 5 }
        }
        return b
    }

    /// 整个查询：每个词都要命中，分数相加；多个词时最后一个词命中名字再加分。
    public static func score(_ terms: [String], _ c: Candidate) -> Scored? {
        guard !terms.isEmpty else { return Scored(score: 0, highlights: [], nameIndex: 0) }
        // 条目路径：把多个词连起来也试一次（sy pwd ≈ sypwd），取高的
        var total = 0
        var hl = Set<Int>()
        let multi = terms.count > 1
        for (i, t) in terms.enumerated() {
            guard var s = atom(t, c, usePath: multi) else {
                if multi, !c.segments.isEmpty, let joined = atom(terms.joined(), c, usePath: false) {
                    return joined
                }
                return nil
            }
            if multi && i == terms.count - 1 && s.score >= nameBase { s.score += 2000 }
            total += s.score
            if s.nameIndex == 0 { hl.formUnion(s.highlights) }
        }
        return Scored(score: total, highlights: hl.sorted(), nameIndex: 0)
    }
}
