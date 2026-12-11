import Foundation

/// 剪贴板窗口底部的类型下拉。「链接」也包括带链接的文字，「文字」只要不带链接的（照 CVAssistant itemMatchesContentFilter）。
public enum ClipKindFilter: Int, CaseIterable, Sendable {
    case all, text, link, image, file

    public var title: String {
        switch self {
        case .all: return "全部"
        case .text: return "文字"
        case .link: return "链接"
        case .image: return "图片"
        case .file: return "文件"
        }
    }

    public var symbol: String {
        switch self {
        case .all: return "square.grid.2x2"
        case .text: return "text.alignleft"
        case .link: return "link"
        case .image: return "photo"
        case .file: return "doc"
        }
    }

    /// 交给库查询的类型（空 = 不限）
    var storeTypes: [ClipType] {
        switch self {
        case .all: return []
        case .text: return [.text]
        case .link: return [.url, .text]
        case .image: return [.image]
        case .file: return [.file]
        }
    }

    public func matches(_ c: ClipItem) -> Bool {
        switch self {
        case .all: return true
        case .text: return c.type == .text && ClipText.links(in: c.fullText, limit: 1).isEmpty
        case .link: return c.type == .url || (c.type == .text && !ClipText.links(in: c.fullText, limit: 1).isEmpty)
        case .image: return c.type == .image
        case .file: return c.type == .file
        }
    }
}

extension ClipboardStore {
    /// 剪贴板窗口的列表：搜索框按空白分词（每个词都要在正文、链接、来源 app 里出现），再按类型下拉过滤。最近的在前。
    public func browse(search: String, kind: ClipKindFilter, limit: Int = 500) throws -> [ClipItem] {
        let terms = search.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        return try query(terms: terms, types: kind.storeTypes, limit: limit).filter(kind.matches)
    }
}
