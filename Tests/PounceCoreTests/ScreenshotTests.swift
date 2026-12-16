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
        // 在左下角画一个白色实心序号
        let a = Annotation(kind: .number, points: [CGPoint(x: 20, y: 20)], color: .white, size: 10, text: "1")
        let out = try #require(ScreenshotRenderer.render(base: base, screenSize: CGSize(width: 400, height: 200), rect: rect, annotations: [a]))
        // (20,20) 点在左下角 -> 像素 (40, 400-40)，圆边上（偏 14 像素）是白的
        let p = pixel(out, 40 + 14, 400 - 40)
        #expect(p.0 > 200 && p.1 > 200 && p.2 > 200)
        #expect(pixel(out, 300, 100).0 > 200 && pixel(out, 300, 100).1 < 60, "别处还是红的")
    }

    @Test func mosaicBlursOnlyInside() throws {
        let base = makeScreen()
        let m = Annotation(kind: .mosaic, points: [CGPoint(x: 180, y: 50), CGPoint(x: 220, y: 150)], color: .red, size: 4)
        let out = try #require(ScreenshotRenderer.render(base: base, screenSize: CGSize(width: 400, height: 200),
                                                         rect: CGRect(x: 0, y: 0, width: 400, height: 200), annotations: [m]))
        #expect(pixel(out, 10, 200).0 > 200 && pixel(out, 10, 200).2 < 60, "马赛克外面没变")
        #expect(!m.isEmpty && Annotation(kind: .rect, points: [.zero, CGPoint(x: 1, y: 1)], color: .red, size: 2).isEmpty)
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
