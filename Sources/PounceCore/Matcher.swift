import Foundation

/// 模糊打分，常数沿用 fzf v2 / nucleo：命中字符 16 分，词首加分，跳过字符扣分。
/// 用一次 O(n·m) 的动态规划找最好的命中位置。只给短字符串用（app 名、条目路径、文件名）。
public enum Matcher {
    public static let scoreMatch = 16
    public static let gapStart = -3
    public static let gapExtension = -1
    public static let bonusBoundary = 8          // 分隔符后面
    public static let bonusBoundaryWhite = 10    // 空格或开头
    public static let bonusCamel = 7
    public static let bonusConsecutive = 4
    public static let bonusFirstCharMultiplier = 2

    public struct Result: Sendable, Equatable {
        public var score: Int
        public var positions: [Int]   // 命中的 Character 下标
        public var isPrefix: Bool     // 从第 0 个字符开始连续命中整个查询
        public var isExact: Bool      // 去掉扩展名后和查询完全一样（不分大小写）
    }

    enum CharClass { case white, delimiter, lower, upper, digit, cjk, other }

    static func charClass(_ c: Character) -> CharClass {
        if c == " " || c == "\t" { return .white }
        if "/-_.:,;()[]{}·•›>|\\".contains(c) { return .delimiter }
        guard let u = c.unicodeScalars.first else { return .other }
        if c.isLowercase && u.isASCII { return .lower }
        if c.isUppercase && u.isASCII { return .upper }
        if c.isNumber && u.isASCII { return .digit }
        if (0x3400...0x9FFF).contains(u.value) || (0xF900...0xFAFF).contains(u.value) { return .cjk }
        if c.isLetter { return c.isUppercase ? .upper : .lower }
        return .other
    }

    static func bonus(prev: CharClass, cur: CharClass) -> Int {
        switch cur {
        case .white, .delimiter: return 0
        case .cjk: return bonusBoundary            // 每个汉字都算词首
        default:
            switch prev {
            case .white: return bonusBoundaryWhite
            case .delimiter, .cjk: return bonusBoundary
            case .lower: return (cur == .upper) ? bonusCamel : 0
            case .other: return bonusBoundary
            case .digit: return (cur == .digit) ? 0 : bonusCamel
            case .upper: return 0
            }
        }
    }

    /// 预处理过的候选串，可复用。
    public struct Prepared: Sendable {
        public let original: String
        let chars: [Character]
        let lower: [Character]
        let bonuses: [Int]
        let stem: String      // 去扩展名的小写

        public init(_ s: String) {
            original = s
            chars = Array(s.prefix(512))
            lower = chars.map { c in
                let l = String(c).lowercased()
                return l.count == 1 ? Character(l) : c
            }
            var b = [Int](); b.reserveCapacity(chars.count)
            var prev = CharClass.white
            for c in chars { let cc = charClass(c); b.append(bonus(prev: prev, cur: cc)); prev = cc }
            bonuses = b
            let l = s.lowercased()
            if let dot = l.lastIndex(of: "."), dot != l.startIndex { stem = String(l[..<dot]) } else { stem = l }
        }
    }

    /// pattern：一个词。smart case：有大写就区分大小写。
    public static func match(_ pattern: String, _ text: Prepared) -> Result? {
        let pChars = Array(pattern.prefix(64))
        let m = pChars.count, n = text.chars.count
        guard m > 0, n >= m else { return nil }
        let caseSensitive = pChars.contains { $0.isUppercase }
        let p = caseSensitive ? pChars : pChars.map { Character(String($0).lowercased()) }
        let t = caseSensitive ? text.chars : text.lower

        // 先快速检查是不是子序列，并找出第一次和最后一次能命中的范围
        var pi = 0, first = -1
        for (j, c) in t.enumerated() where pi < m && c == p[pi] { if pi == 0 { first = j }; pi += 1 }
        guard pi == m, first >= 0 else { return nil }

        let neg = Int.min / 4
        // H[i*n + j]：p[0...i] 已命中，且 p[i] 命中 t[j] 的最好分数
        var H = [Int](repeating: neg, count: m * n)
        var fromDiag = [Bool](repeating: false, count: m * n)   // 是否和前一个字符连续
        var gapFrom = [Int32](repeating: -1, count: m * n)      // 不连续时，上一个字符命中的位置
        var consecBonus = [Int](repeating: 0, count: m * n)     // 连续段开头的加分

        for i in 0..<m {
            var run = neg         // 从 i-1 行某个 k < j-1 跳过来的最好分数（已扣跳过分）
            var runFrom: Int32 = -1
            for j in 0..<n {
                if i > 0, j >= 2 {
                    let cand = H[(i - 1) * n + (j - 2)]
                    let fromRun = run == neg ? neg : run + gapExtension
                    let fromNew = cand == neg ? neg : cand + gapStart
                    if fromNew >= fromRun { run = fromNew; runFrom = Int32(j - 2) } else { run = fromRun }
                }
                guard t[j] == p[i] else { continue }
                let b = text.bonuses[j]
                if i == 0 {
                    H[j] = scoreMatch + b * bonusFirstCharMultiplier
                    consecBonus[j] = b
                    continue
                }
                guard j >= 1 else { continue }
                var best = neg, diag = false, cb = b
                let d = H[(i - 1) * n + (j - 1)]
                if d != neg {
                    let chainBonus = max(consecBonus[(i - 1) * n + (j - 1)], bonusConsecutive)
                    let s = d + scoreMatch + max(b, chainBonus)
                    best = s; diag = true; cb = max(b, chainBonus)
                }
                if run != neg {
                    let s = run + scoreMatch + b
                    if s > best { best = s; diag = false; cb = b }
                }
                if best != neg {
                    H[i * n + j] = best
                    fromDiag[i * n + j] = diag
                    consecBonus[i * n + j] = cb
                    if !diag { gapFrom[i * n + j] = runFrom }
                }
            }
        }
        // 取最后一行最大值
        var bestJ = -1, bestS = neg
        for j in 0..<n where H[(m - 1) * n + j] > bestS { bestS = H[(m - 1) * n + j]; bestJ = j }
        guard bestJ >= 0, bestS != neg else { return nil }
        // 回溯位置
        var pos = [Int](repeating: 0, count: m)
        var j = bestJ
        for i in stride(from: m - 1, through: 0, by: -1) {
            pos[i] = j
            if i == 0 { break }
            let k = i * n + j
            if fromDiag[k] { j -= 1 } else { j = Int(gapFrom[k]); if j < 0 { break } }
        }
        let isPrefix = pos[0] == 0 && zip(pos, pos.dropFirst()).allSatisfy { $1 == $0 + 1 }
        let isExact = text.stem == p.map(String.init).joined().lowercased() || text.original.lowercased() == pattern.lowercased()
        return Result(score: bestS, positions: pos, isPrefix: isPrefix, isExact: isExact)
    }

    public static func match(_ pattern: String, _ text: String) -> Result? { match(pattern, Prepared(text)) }
}
