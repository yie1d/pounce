import CryptoKit
import Foundation

/// 剪贴板一条的类型。rawValue 就是 .text .url .image .file 里点后面的词。
public enum ClipType: String, Sendable, CaseIterable {
    case text, url, image, file
}

/// 剪贴板历史的一条。
public struct ClipItem: Sendable, Equatable, Identifiable {
    public var id: String
    public var type: ClipType
    public var preview: String          // 列表显示用：前 3 行
    public var fullText: String         // 文字 / 链接：全文；文件：路径（换行分隔）；图片：原图路径
    public var paths: [String]          // 文件类
    public var imagePath: String?       // 图片原图
    public var thumbPath: String?       // 图片 56 px 缩略图
    public var width: Int
    public var height: Int
    public var appName: String?
    public var appBundleID: String?
    public var hash: String
    public var createdAt: Date

    public init(id: String = UUID().uuidString, type: ClipType, preview: String, fullText: String, paths: [String] = [],
                imagePath: String? = nil, thumbPath: String? = nil, width: Int = 0, height: Int = 0,
                appName: String? = nil, appBundleID: String? = nil,
                hash: String, createdAt: Date = Date()) {
        self.id = id; self.type = type; self.preview = preview; self.fullText = fullText; self.paths = paths
        self.imagePath = imagePath; self.thumbPath = thumbPath; self.width = width; self.height = height
        self.appName = appName; self.appBundleID = appBundleID
        self.hash = hash; self.createdAt = createdAt
    }
}

/// 写入方（来源 app）
public struct ClipSource: Sendable, Equatable {
    public var name: String?
    public var bundleID: String?
    public init(name: String? = nil, bundleID: String? = nil) {
        self.name = name; self.bundleID = bundleID
    }
}

/// 文字规范化、预览、哈希、类型判断。
public enum ClipText {
    public static func normalized(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 前 3 个非空行，每行最多 200 字
    public static func preview(_ text: String, lines: Int = 3) -> String {
        let ls = normalized(text).split(separator: "\n", omittingEmptySubsequences: true)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return ls.prefix(lines).map { $0.count > 200 ? String($0.prefix(200)) + "…" : $0 }.joined(separator: "\n")
    }

    /// 整段是 http(s) 网址就是链接
    public static func type(of text: String) -> ClipType {
        let t = normalized(text)
        guard !t.contains(where: { $0.isWhitespace }), let u = URL(string: t),
              let s = u.scheme?.lowercased(), s == "http" || s == "https", u.host != nil else { return .text }
        return .url
    }

    public static func hash(_ text: String) -> String { hash(Data(normalized(text).utf8)) }
    public static func hash(paths: [String]) -> String { hash(Data(("file:" + paths.joined(separator: "\u{1F}")).utf8)) }
    public static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// 文字里的 http(s) 链接，去重，最多 limit 个
    public static func links(in text: String, limit: Int = 20) -> [String] {
        let t = normalized(text)
        guard !t.isEmpty, let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return [] }
        var out: [String] = []
        var seen = Set<String>()
        for m in det.matches(in: t, range: NSRange(t.startIndex..., in: t)) {
            guard let u = m.url, let s = u.scheme?.lowercased(), s == "http" || s == "https", u.host != nil else { continue }
            if seen.insert(u.absoluteString).inserted { out.append(u.absoluteString) }
            if out.count >= limit { break }
        }
        return out
    }

    /// 多久之前：刚刚 / 5 分钟前 / 3 小时前 / 2 天前 / 11月3日
    public static func ago(_ d: Date, now: Date = Date()) -> String {
        let s = max(0, now.timeIntervalSince(d))
        if s < 60 { return "刚刚" }
        if s < 3600 { return "\(Int(s / 60)) 分钟前" }
        if s < 86400 { return "\(Int(s / 3600)) 小时前" }
        if s < 86400 * 30 { return "\(Int(s / 86400)) 天前" }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: d)
        let nowYear = Calendar.current.component(.year, from: now)
        let md = "\(c.month ?? 0)月\(c.day ?? 0)日"
        return c.year == nowYear ? md : "\(c.year ?? 0)年" + md
    }
}
