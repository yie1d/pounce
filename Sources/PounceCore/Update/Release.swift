import Foundation

/// GitHub 上的一个版本（只取更新要用的几项）
public struct Release: Equatable, Sendable {
    public var version: String      // "0.3.0"，去掉了 tag 前面的 v
    public var notes: String
    public var zipURL: URL
    public var pageURL: URL?

    public init(version: String, notes: String, zipURL: URL, pageURL: URL? = nil) {
        self.version = version; self.notes = notes; self.zipURL = zipURL; self.pageURL = pageURL
    }

    /// 解析 GitHub API `releases/latest` 的返回；没有 Pounce.zip 就是 nil
    public static func parse(_ data: Data) -> Release? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = o["tag_name"] as? String,
              let assets = o["assets"] as? [[String: Any]],
              let zip = assets.first(where: { ($0["name"] as? String) == "Pounce.zip" }),
              let s = zip["browser_download_url"] as? String, let url = URL(string: s) else { return nil }
        let page = (o["html_url"] as? String).flatMap(URL.init(string:))
        return Release(version: tag.hasPrefix("v") ? String(tag.dropFirst()) : tag,
                       notes: (o["body"] as? String) ?? "", zipURL: url, pageURL: page)
    }

    /// a 比 b 新吗？按点分的数字逐段比，"0.10.0" > "0.9.1"；认不出的段当 0
    public static func isNewer(_ a: String, than b: String) -> Bool {
        let x = parts(a), y = parts(b)
        for i in 0..<max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    private static func parts(_ v: String) -> [Int] {
        let core = v.split(separator: "-").first.map(String.init) ?? v      // "0.3.0-beta" 只看 0.3.0
        return core.split(separator: ".").map { Int($0) ?? 0 }
    }
}
