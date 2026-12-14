import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 剪贴板图片：转成 PNG、做 56 px 缩略图、存到图片目录。照 CVAssistant ClipboardResourceStore。
public enum ClipboardImages {
    public struct Prepared: Sendable {
        public let png: Data
        public let thumb: Data?
        public let width: Int
        public let height: Int
    }

    /// 任意图片数据（png / tiff / jpeg / heic / pdf）→ PNG 原图 + 缩略图。不是图片返回 nil。
    public static func prepare(_ data: Data, thumbMaxPixel: Int = 56) -> Prepared? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let png = pngData(img) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbMaxPixel,
        ]
        let th = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary).flatMap(pngData)
        return Prepared(png: png, thumb: th, width: img.width, height: img.height)
    }

    /// 存原图和缩略图，文件名用内容哈希；已经有就不重写。权限 600。
    public static func save(_ p: Prepared, hash: String, dir: String) throws -> (image: String, thumb: String?) {
        let fm = FileManager.default
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let imagePath = dir + "/" + hash + ".png"
        try write(p.png, to: imagePath)
        var thumbPath: String?
        if let t = p.thumb {
            let tp = dir + "/" + hash + ".thumb.png"
            try write(t, to: tp)
            thumbPath = tp
        }
        return (imagePath, thumbPath)
    }

    static func write(_ d: Data, to path: String) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: path) { return }
        try d.write(to: URL(fileURLWithPath: path), options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
    }

    static func pngData(_ img: CGImage) -> Data? {
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, nil)
        guard CGImageDestinationFinalize(dst) else { return nil }
        return out as Data
    }
}
