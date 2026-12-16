import Foundation
import CoreGraphics
import CoreText
import Testing
@testable import PounceCore

/// 截图：出图裁剪、标注、识字。
@Suite struct ScreenshotTests {
    /// 400×200 点的「屏幕」，2 倍像素；左半红右半蓝，可选写一行字
    func makeScreen(text: String? = nil) -> CGImage {
        let ctx = CGContext(data: nil, width: 800, height: 400, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 400))
        ctx.setFillColor(CGColor(srgbRed: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 400, y: 0, width: 400, height: 400))
        if let text {
            ctx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 800, height: 400))
            ctx.scaleBy(x: 2, y: 2)
            ScreenshotRenderer.drawText(text, at: CGPoint(x: 20, y: 90), size: 28, color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1), in: ctx)
        }
        return ctx.makeImage()!
    }

    func pixel(_ img: CGImage, _ x: Int, _ y: Int) -> (UInt8, UInt8, UInt8) {
        let ctx = CGContext(data: nil, width: img.width, height: img.height, bitsPerComponent: 8, bytesPerRow: img.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        let p = ctx.data!.bindMemory(to: UInt8.self, capacity: img.width * img.height * 4)
        let i = (y * img.width + x) * 4   // 位图内存首行是图的最上面一行，y 从上往下
        return (p[i], p[i + 1], p[i + 2])
    }

    @Test func cropKeepsRetinaPixels() throws {
        let base = makeScreen()
        // 屏幕里的点 (150, 50) 起 100×100，跨过红蓝分界（x = 200）
        let out = try #require(ScreenshotRenderer.render(base: base, screenSize: CGSize(width: 400, height: 200),
                                                         rect: CGRect(x: 150, y: 50, width: 100, height: 100), annotations: []))
        #expect(out.width == 200 && out.height == 200, "按 2 倍像素出图")
        #expect(pixel(out, 10, 100).0 > 200, "左边是红的")
        #expect(pixel(out, 190, 100).2 > 200, "右边是蓝的")
    }

    @Test func annotationsDrawnAtRightPlace() throws {
        let base = makeScreen()
        let rect = CGRect(x: 0, y: 0, width: 200, height: 200)
        // 左下角一笔白色横线：(10,20) 到 (60,20)，8 点粗
        let a = Annotation(kind: .pen, points: [CGPoint(x: 10, y: 20), CGPoint(x: 60, y: 20)], color: .white, size: 8)
        let out = try #require(ScreenshotRenderer.render(base: base, screenSize: CGSize(width: 400, height: 200), rect: rect, annotations: [a]))
        // (35,20) 点在左下角 -> 像素 (70, 400-40)
        let p = pixel(out, 70, 400 - 40)
        #expect(p.0 > 200 && p.1 > 200 && p.2 > 200)
        #expect(pixel(out, 300, 100).0 > 200 && pixel(out, 300, 100).1 < 60, "别处还是红的")
    }

    @Test func mosaicStrokeOnlyAlongPath() throws {
        let base = makeScreen(text: "Pounce 截图识字")
        // 沿着那行字横着涂一笔：y = 100，20 点宽
        let m = Annotation(kind: .mosaic, points: [CGPoint(x: 20, y: 100), CGPoint(x: 200, y: 100)], color: .red, size: 20)
        let screen = CGSize(width: 400, height: 200), all = CGRect(x: 0, y: 0, width: 400, height: 200)
        let out = try #require(ScreenshotRenderer.render(base: base, screenSize: screen, rect: all, annotations: [m]))
        let orig = try #require(ScreenshotRenderer.render(base: base, screenSize: screen, rect: all, annotations: []))
        // 笔画外面没变
        for (x, y) in [(10, 30), (600, 200), (300, 380)] { #expect(pixel(out, x, y) == pixel(orig, x, y)) }
        // 笔画里面：同一个 10 点的方块（x 100–110、y 100–110 点）颜色一样
        let block = [(202, 182), (217, 182), (202, 197), (217, 197)].map { pixel(out, $0.0, $0.1) }
        #expect(Set(block.map { "\($0)" }).count == 1, Comment(rawValue: "\(block)"))
        // 字被盖住了：笔画里有和原图不一样的像素
        let changed = stride(from: 60, to: 400, by: 6).contains { pixel(out, $0, 200) != pixel(orig, $0, 200) }
        #expect(changed)
        #expect(!m.isEmpty && Annotation(kind: .rect, points: [.zero, CGPoint(x: 1, y: 1)], color: .red, size: 2).isEmpty)
        #expect(Annotation.Kind.pen.isStroke && Annotation.Kind.mosaic.isStroke && !Annotation.Kind.rect.isStroke)
    }

    @Test func hitOnlyOnTheLine() {
        let r = Annotation(kind: .rect, points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 100)], color: .red, size: 4)
        #expect(r.hit(CGPoint(x: 1, y: 50), tolerance: 4), "边上点得中")
        #expect(!r.hit(CGPoint(x: 50, y: 50), tolerance: 4), "框里面点不中，能接着画")
        let a = Annotation(kind: .arrow, points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], color: .red, size: 4)
        #expect(a.hit(CGPoint(x: 50, y: 3), tolerance: 4))
        #expect(!a.hit(CGPoint(x: 50, y: 30), tolerance: 4))
        let pen = Annotation(kind: .pen, points: [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 0)], color: .red, size: 4)
        #expect(!pen.hit(CGPoint(x: 50, y: 0), tolerance: 4), "画笔点不中")
    }

    @Test func ocrReadsChineseAndEnglish() async throws {
        let img = makeScreen(text: "Pounce 截图识字")
        let t = try await OCR.recognize(img)
        #expect(t.contains("Pounce"), Comment(rawValue: t))
        #expect(t.contains("截图"), Comment(rawValue: t))
    }

    @Test func linesInReadingOrder() {
        let s = OCR.assembleFragments([
            (CGRect(x: 0.5, y: 0.8, width: 0.2, height: 0.05), "世界"),
            (CGRect(x: 0.1, y: 0.81, width: 0.2, height: 0.05), "你好"),
            (CGRect(x: 0.1, y: 0.5, width: 0.3, height: 0.05), "第二行"),
        ])
        #expect(s == "你好 世界\n第二行")
    }
}
