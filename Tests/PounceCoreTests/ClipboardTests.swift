import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import PounceCore

/// 剪贴板历史：去重、挪到最上面、条数上限、过滤规则、类型过滤搜索。
@Suite struct ClipboardTests {
    let dir: String
    let store: ClipboardStore
    let rec: ClipboardRecorder

    init() throws {
        dir = NSTemporaryDirectory() + "pounce-clip-test-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        store = try ClipboardStore(path: dir + "/clipboard.sqlite", imagesDir: dir + "/clipboard/images")
        rec = ClipboardRecorder(store: store)
    }

    func cleanup() { try? FileManager.default.removeItem(atPath: dir) }

    @discardableResult
    func text(_ s: String, app: String? = nil, max: Int = 500) -> ClipboardRecorder.Result {
        rec.record(ClipboardContent(types: ["public.utf8-plain-text"], front: ClipSource(name: app ?? "Notes", bundleID: "com.apple.Notes"), string: s),
                   maxItems: max, excluded: [])
    }

    func all() throws -> [ClipItem] { try store.query() }

    static func png(width: Int, height: Int, gray: CGFloat = 0.5) -> Data {
        let cs = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: gray, green: 0.2, blue: 0.8, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let out = NSMutableData()
        let dst = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
        CGImageDestinationFinalize(dst)
        return out as Data
    }

    // MARK: 去重

    @Test func sameAsLatestIsSkipped() throws {
        defer { cleanup() }
        guard case .stored(.added) = text("hello") else { Issue.record("第一次应该新加"); return }
        #expect(text("hello") == .stored(.duplicate))
        #expect(text("  hello\r\n") == .stored(.duplicate))   // 规范化后一样
        #expect(store.count() == 1)
    }

    @Test func sameAsOlderMovesToTop() throws {
        defer { cleanup() }
        text("a"); text("b"); text("c")
        let before = try all()
        #expect(before.map(\.fullText) == ["c", "b", "a"])
        let r = text("a", app: "Safari")
        guard case .stored(.promoted(let id)) = r else { Issue.record("应该挪到最上面，实际 \(r)"); return }
        let after = try all()
        #expect(after.map(\.fullText) == ["a", "c", "b"])
        #expect(after[0].id == id && id == before[2].id)       // 还是原来那条，不是新的一条
        #expect(after[0].appName == "Safari")                   // 来源更新
        #expect(store.count() == 3)
    }

    @Test func promoteByID() throws {
        defer { cleanup() }
        text("x"); text("y"); text("z")
        let x = try all().last!
        #expect(store.promote(id: x.id))
        #expect(try all().map(\.fullText) == ["x", "z", "y"])
    }

    // MARK: 条数上限

    @Test func trimDeletesOldest() throws {
        defer { cleanup() }
        for i in 0..<15 { text("item \(i)", max: 10) }
        let items = try all()
        #expect(items.count == 10)
        #expect(items.first?.fullText == "item 14")
        #expect(items.last?.fullText == "item 5")
    }

    @Test func trimDeletesImageFiles() throws {
        defer { cleanup() }
        let r = rec.record(ClipboardContent(types: ["public.png"], imageData: Self.png(width: 300, height: 200)), maxItems: 3, excluded: [])
        guard case .stored(.added(let id)) = r, let img = store.item(id: id) else { Issue.record("图片没记上：\(r)"); return }
        let fm = FileManager.default
        #expect(img.type == .image && img.width == 300 && img.height == 200)
        let ip = try #require(img.imagePath), tp = try #require(img.thumbPath)
        #expect(fm.fileExists(atPath: ip) && fm.fileExists(atPath: tp))
        // 缩略图最长边 56
        let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: tp) as CFURL, nil)
        let th = CGImageSourceCreateImageAtIndex(src!, 0, nil)!
        #expect(max(th.width, th.height) == 56)
        // 权限 600
        #expect((try fm.attributesOfItem(atPath: ip)[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        for i in 0..<3 { text("t\(i)", max: 3) }
        #expect(store.item(id: id) == nil)
        #expect(!fm.fileExists(atPath: ip) && !fm.fileExists(atPath: tp))
    }

    @Test func dbFileIs600() throws {
        defer { cleanup() }
        let perm = try FileManager.default.attributesOfItem(atPath: store.path)[.posixPermissions] as? NSNumber
        #expect(perm?.intValue == 0o600)
    }

    // MARK: 删除 / 撤销

    @Test func deleteAndRestore() throws {
        defer { cleanup() }
        let r = rec.record(ClipboardContent(types: ["public.png"], imageData: Self.png(width: 20, height: 20)), maxItems: 10, excluded: [])
        guard case .stored(.added(let id)) = r else { Issue.record("\(r)"); return }
        text("after")
        let d = try #require(try store.delete(id: id, keepResources: true))
        #expect(FileManager.default.fileExists(atPath: d.imagePath!))   // 留着图片等撤销
        #expect(store.count() == 1)
        try store.restore(d)
        #expect(try all().map(\.id) == [try all()[0].id, id])
        #expect(store.count() == 2)
        // 同一张图还有别的条引用时不删文件
        store.purgeResources(d)
        #expect(FileManager.default.fileExists(atPath: d.imagePath!))
        try store.clearAll()
        #expect(store.count() == 0)
        #expect(!FileManager.default.fileExists(atPath: d.imagePath!))
    }

    // MARK: 过滤规则

    @Test func markersAreSkipped() throws {
        defer { cleanup() }
        for m in ["org.nspasteboard.ConcealedType", "org.nspasteboard.TransientType", "org.nspasteboard.AutoGeneratedType", "com.agilebits.onepassword"] {
            let r = rec.record(ClipboardContent(types: ["public.utf8-plain-text", m], string: "secret"), maxItems: 10, excluded: [])
            #expect(r == .skipped(.marker), "\(m)")
        }
        #expect(store.count() == 0)
    }

    @Test func excludedApps() throws {
        defer { cleanup() }
        let ex = ["com.1password.1password", "钥匙串访问"]
        let byFront = rec.record(ClipboardContent(types: ["public.utf8-plain-text"], front: ClipSource(name: "1Password", bundleID: "com.1Password.1password"), string: "p"),
                                 maxItems: 10, excluded: ex)
        #expect(byFront == .skipped(.excludedApp))   // Bundle ID 不分大小写
        let byName = rec.record(ClipboardContent(types: ["public.utf8-plain-text"], front: ClipSource(name: "钥匙串访问", bundleID: "com.apple.keychainaccess"), string: "p"),
                                maxItems: 10, excluded: ex)
        #expect(byName == .skipped(.excludedApp))
        // 前台是别的 app，但剪贴板声明写入方是排除的 app
        let byDeclared = rec.record(ClipboardContent(types: ["public.utf8-plain-text", ClipboardFilter.sourceType],
                                                     front: ClipSource(name: "Safari", bundleID: "com.apple.Safari"),
                                                     declared: ClipSource(name: nil, bundleID: "com.1password.1password"), string: "p"),
                                    maxItems: 10, excluded: ex)
        #expect(byDeclared == .skipped(.excludedApp))
        let ok = rec.record(ClipboardContent(types: ["public.utf8-plain-text"], front: ClipSource(name: "Safari", bundleID: "com.apple.Safari"), string: "p"),
                            maxItems: 10, excluded: ex)
        guard case .stored(.added) = ok else { Issue.record("\(ok)"); return }
    }

    @Test func tempHiddenFiles() throws {
        defer { cleanup() }
        #expect(ClipboardFilter.isTempHidden(path: "/tmp/.1-sunloginclient-abc"))
        #expect(ClipboardFilter.isTempHidden(path: "/private/var/folders/xx/T/.hidden"))
        #expect(!ClipboardFilter.isTempHidden(path: "/tmp/visible.txt"))
        #expect(!ClipboardFilter.isTempHidden(path: "/Users/me/.zshrc"))
        #expect(!ClipboardFilter.isTempHidden(path: "/tmp/."))
        let all = rec.record(ClipboardContent(types: ["public.file-url"], filePaths: ["/tmp/.1-sunloginclient-a", "/tmp/.2-sunloginclient-b"], string: "/tmp/.1-sunloginclient-a"),
                             maxItems: 10, excluded: [])
        #expect(all == .skipped(.tempHidden))
        #expect(store.count() == 0)   // 也不退回记成路径文字
        let mixed = rec.record(ClipboardContent(types: ["public.file-url"], filePaths: ["/tmp/.x", "/Users/me/a.txt"]), maxItems: 10, excluded: [])
        guard case .stored(.added(let id)) = mixed else { Issue.record("\(mixed)"); return }
        #expect(store.item(id: id)?.paths == ["/Users/me/a.txt"])
    }

    @Test func emptyIsSkipped() throws {
        defer { cleanup() }
        #expect(text("   \n ") == .skipped(.empty))
        #expect(rec.record(ClipboardContent(types: ["com.foo"]), maxItems: 10, excluded: []) == .skipped(.empty))
    }

    // MARK: 类型和搜索

    @Test func typesDetected() {
        #expect(ClipText.type(of: "https://example.com/a?b=1") == .url)
        #expect(ClipText.type(of: "  http://x.cn  ") == .url)
        #expect(ClipText.type(of: "see https://example.com") == .text)
        #expect(ClipText.type(of: "example.com") == .text)
        #expect(ClipText.preview("1\n\n2\n3\n4") == "1\n2\n3")
        #expect(ClipText.links(in: "a https://a.com b https://b.com/x https://a.com") == ["https://a.com", "https://b.com/x"])
    }

    @Test func typeFilteredSearch() throws {
        defer { cleanup() }
        let cfg = Config()
        let p = ClipboardProvider(store: store)
        p.reload(config: cfg)
        text("订单 12345", app: "微信")
        text("https://shop.example.com/order/1", app: "Safari")
        _ = rec.record(ClipboardContent(types: ["public.png"], front: ClipSource(name: "截图"), imageData: Self.png(width: 10, height: 10)), maxItems: 500, excluded: [])
        _ = rec.record(ClipboardContent(types: ["public.file-url"], front: ClipSource(name: "访达"), filePaths: ["/Users/me/订单.xlsx"]), maxItems: 500, excluded: [])
        text("100% 完成", app: "Notes")

        func s(_ raw: String) -> [Item] { p.search(QueryParser.parse(raw, config: cfg, forced: .clipboard), limit: 50, cancel: CancelToken()) }

        // 空查询：全部，最近的在最上面（分数递减）
        let everything = s("")
        #expect(everything.count == 5)
        #expect(everything.first?.title == "100% 完成")
        #expect(everything.map(\.score) == everything.map(\.score).sorted(by: >))
        // 只打一个 .image 也当类型
        let q = QueryParser.parse(".image", config: cfg, forced: .clipboard)
        #expect(q.types == ["image"] && q.terms.isEmpty)
        #expect(s(".image").map(\.title) == ["图片 10 × 10"])
        if case .image = s(".image").first?.icon {} else { Issue.record("图片应该用缩略图图标") }
        #expect(s(".url").count == 1)
        #expect(s(".file").count == 1)
        #expect(s(".text").map(\.title) == ["100% 完成", "订单 12345"])
        // 正文、文件名、来源 app 都能搜
        #expect(s("订单").count == 2)
        #expect(s("订单 .text").map(\.title) == ["订单 12345"])
        #expect(s("safari").count == 1)                          // 来源 app，不分大小写
        #expect(s("微信").first?.subtitle.hasPrefix("微信 · ") == true)
        #expect(s("order").count == 1)
        // LIKE 通配符要转义
        #expect(s("100%").count == 1)
        #expect(s("%").count == 1)
        // 不认得的点开头词当普通词
        #expect(s(".xlsx").count == 1)                          // 当成词搜到文件路径
        #expect(ClipboardProvider.split(QueryParser.parse("a .env", config: cfg, forced: .clipboard)).terms == ["a", ".env"])
        // 高亮
        #expect(s("12345").first?.highlights == [3, 4, 5, 6, 7])
    }

    /// 剪贴板窗口：搜索框分词 + 类型下拉。「链接」含带链接的文字，「文字」不含。
    @Test func windowBrowse() throws {
        defer { cleanup() }
        text("订单 12345", app: "微信")
        text("看这个 https://a.example.com/x 很好", app: "Notes")
        text("https://shop.example.com/order/1", app: "Safari")
        _ = rec.record(ClipboardContent(types: ["public.png"], front: ClipSource(name: "截图"), imageData: Self.png(width: 10, height: 10)), maxItems: 500, excluded: [])
        _ = rec.record(ClipboardContent(types: ["public.file-url"], front: ClipSource(name: "访达"), filePaths: ["/Users/me/订单.xlsx"]), maxItems: 500, excluded: [])

        func b(_ q: String, _ k: ClipKindFilter) throws -> [String] { try store.browse(search: q, kind: k).map(\.preview) }
        #expect(try b("", .all).count == 5)
        #expect(try b("", .text) == ["订单 12345"])
        #expect(try b("", .link) == ["https://shop.example.com/order/1", "看这个 https://a.example.com/x 很好"])
        #expect(try b("", .image) == ["图片 10 × 10"])
        #expect(try b("", .file) == ["订单.xlsx"])
        // 多个词都要命中；来源 app 也能搜
        #expect(try b("  订单   12345 ", .all) == ["订单 12345"])
        #expect(try b("订单", .all).count == 2)
        #expect(try b("safari", .link).count == 1)
        #expect(try b("safari", .text).isEmpty)
    }

    @Test func ago() {
        let now = Date()
        #expect(ClipText.ago(now.addingTimeInterval(-10), now: now) == "刚刚")
        #expect(ClipText.ago(now.addingTimeInterval(-300), now: now) == "5 分钟前")
        #expect(ClipText.ago(now.addingTimeInterval(-7200), now: now) == "2 小时前")
        #expect(ClipText.ago(now.addingTimeInterval(-86400 * 3), now: now) == "3 天前")
    }
}
