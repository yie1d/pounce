import Foundation

/// 汉字读音表（pinyin-data，去声调）。给含汉字的名字生成两种备用 key：
/// - 全拼：每个音节前后加空格，`项目上云` → `xiang mu shang yun`，首字母打法也能拿到词首加分
/// - 首字母：`xmsy`
/// 多音字列出所有读音组合，上限 16 种。
public final class PinyinTable: @unchecked Sendable {
    public static let shared = PinyinTable()
    public static let maxCombos = 16

    private var table: [Character: [String]] = [:]
    private let lock = NSLock()
    private var loaded = false

    public struct Key: Sendable {
        public let text: String
        /// key 里每个字符对应原名第几个字符（-1 表示空格）
        public let map: [Int]
    }

    private func ensureLoaded() {
        lock.lock(); defer { lock.unlock() }
        guard !loaded else { return }
        loaded = true
        guard let url = Self.resourceURL("pinyin", "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.split(separator: "\n") {
            guard let first = line.first, first != "#" else { continue }
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2 else { continue }
            table[first] = parts[1].split(separator: ",").map(String.init)
        }
    }

    /// 找资源文件。不用 Bundle.module：它找不到时会直接 fatalError 让进程退出。
    static func resourceURL(_ name: String, _ ext: String) -> URL? {
        let bundleName = "Pounce_PounceCore.bundle"
        var dirs: [URL?] = [Bundle.main.resourceURL, Bundle.main.bundleURL, Bundle.main.executableURL?.deletingLastPathComponent()]
        if let e = ProcessInfo.processInfo.environment["PACKAGE_RESOURCE_BUNDLE_PATH"] { dirs.insert(URL(fileURLWithPath: e).deletingLastPathComponent(), at: 0) }
        for d in dirs.compactMap({ $0 }) {
            if let b = Bundle(url: d.appendingPathComponent(bundleName)), let u = b.url(forResource: name, withExtension: ext) { return u }
        }
        return nil
    }

    public func readings(_ c: Character) -> [String]? {
        ensureLoaded()
        return table[c]
    }

    public static func containsCJK(_ s: String) -> Bool {
        s.unicodeScalars.contains { (0x3400...0x9FFF).contains($0.value) }
    }

    /// 生成全拼 key 和首字母 key（每种读音组合各一对）。没有汉字返回空。
    public func keys(for name: String) -> [Key] {
        guard Self.containsCJK(name) else { return [] }
        ensureLoaded()
        let chars = Array(name)
        // 每个位置的候选读音
        var options: [[String]?] = chars.map { c in
            guard let u = c.unicodeScalars.first, (0x3400...0x9FFF).contains(u.value) else { return nil }
            return table[c]
        }
        // 组合数超上限时，从后往前把多音字裁成一个读音
        func combos() -> Int { options.reduce(1) { $0 * max(1, $1?.count ?? 1) } }
        var idx = options.count - 1
        while combos() > Self.maxCombos && idx >= 0 {
            if let o = options[idx], o.count > 1 { options[idx] = [o[0]] }
            idx -= 1
        }
        var results: [Key] = []
        var choice = [Int](repeating: 0, count: chars.count)
        while true {
            var full = "", fmap = [Int](), ini = "", imap = [Int]()
            var lastWasPinyin = false
            for (i, c) in chars.enumerated() {
                if let o = options[i], !o.isEmpty {
                    let r = o[choice[i]]
                    if !full.isEmpty && !full.hasSuffix(" ") { full += " "; fmap.append(-1) }
                    for ch in r { full.append(ch); fmap.append(i) }
                    full += " "; fmap.append(-1)
                    if let f = r.first { ini.append(f); imap.append(i) }
                    lastWasPinyin = true
                } else {
                    let l = String(c).lowercased()
                    if lastWasPinyin, c == " " { lastWasPinyin = false; continue }
                    for ch in l { full.append(ch); fmap.append(i); ini.append(ch); imap.append(i) }
                    lastWasPinyin = false
                }
            }
            while full.hasSuffix(" ") { full.removeLast(); fmap.removeLast() }
            results.append(Key(text: full, map: fmap))
            results.append(Key(text: ini, map: imap))
            // 下一个组合
            var k = chars.count - 1
            while k >= 0 {
                let cnt = options[k]?.count ?? 1
                if choice[k] + 1 < cnt { choice[k] += 1; break }
                choice[k] = 0; k -= 1
            }
            if k < 0 { break }
        }
        return results
    }
}
