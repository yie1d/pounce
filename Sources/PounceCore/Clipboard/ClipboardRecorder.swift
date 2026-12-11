import Foundation

/// 从系统剪贴板读到的一次内容（外壳读，这里不依赖 AppKit）。
public struct ClipboardContent: Sendable {
    public var types: [String]          // 剪贴板里的全部类型
    public var front: ClipSource?       // 当时的前台 app
    public var declared: ClipSource?    // org.nspasteboard.source 声明的写入方
    public var filePaths: [String]      // 文件 URL
    public var imageData: Data?         // png / tiff / jpeg / heic / pdf 之一
    public var string: String?

    public init(types: [String], front: ClipSource? = nil, declared: ClipSource? = nil,
                filePaths: [String] = [], imageData: Data? = nil, string: String? = nil) {
        self.types = types; self.front = front; self.declared = declared
        self.filePaths = filePaths; self.imageData = imageData; self.string = string
    }
}

/// 过滤 + 存。先看文件，再看图片，最后看文字（照 CVAssistant PasteboardMonitor.poll）。
public final class ClipboardRecorder: @unchecked Sendable {
    public enum Result: Equatable, Sendable {
        case skipped(ClipboardFilter.Skip)
        case stored(ClipboardStore.AddResult)
        case failed(String)
    }

    public let store: ClipboardStore
    public init(store: ClipboardStore) { self.store = store }

    public func record(_ c: ClipboardContent, maxItems: Int, excluded: [String]) -> Result {
        if let s = ClipboardFilter.check(types: c.types, front: c.front, declared: c.declared, excluded: excluded) {
            return .skipped(s)
        }
        // 来源：有声明的写入方就用它（后台程序写入时前台往往是别的 app）
        let src = c.declared ?? c.front
        do {
            if !c.filePaths.isEmpty {
                let paths = c.filePaths.map { ($0 as NSString).standardizingPath }
                let keep = paths.filter { !ClipboardFilter.isTempHidden(path: $0) }
                // 全是临时隐藏文件：整次不记，也不退回记路径文字
                guard !keep.isEmpty else { return .skipped(.tempHidden) }
                return .stored(try store.add(Self.fileItem(keep, src), maxItems: maxItems))
            }
            if let d = c.imageData, let p = ClipboardImages.prepare(d) {
                let h = ClipText.hash(p.png)
                let saved = try ClipboardImages.save(p, hash: h, dir: store.imagesDir)
                let it = ClipItem(type: .image, preview: "图片 \(p.width) × \(p.height)", fullText: saved.image,
                                  imagePath: saved.image, thumbPath: saved.thumb, width: p.width, height: p.height,
                                  appName: src?.name, appBundleID: src?.bundleID, hash: h)
                let r = try store.add(it, maxItems: maxItems)
                // 已有同样的图：新存的文件就是旧的（同名），不用删
                return .stored(r)
            }
            guard let s = c.string else { return .skipped(.empty) }
            let t = ClipText.normalized(s)
            guard !t.isEmpty else { return .skipped(.empty) }
            let it = ClipItem(type: ClipText.type(of: t), preview: ClipText.preview(t), fullText: t,
                              appName: src?.name, appBundleID: src?.bundleID, hash: ClipText.hash(t))
            return .stored(try store.add(it, maxItems: maxItems))
        } catch {
            return .failed("\(error)")
        }
    }

    static func fileItem(_ paths: [String], _ src: ClipSource?) -> ClipItem {
        let first = paths[0]
        let name = (first as NSString).lastPathComponent
        let preview = paths.count == 1 ? name : "\(name) 等 \(paths.count) 个文件"
        return ClipItem(type: .file, preview: preview, fullText: paths.joined(separator: "\n"), paths: paths,
                        appName: src?.name, appBundleID: src?.bundleID, hash: ClipText.hash(paths: paths))
    }
}
