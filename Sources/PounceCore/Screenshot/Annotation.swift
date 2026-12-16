import Foundation
import CoreGraphics
import CoreText

/// 截图上的一个标注。坐标是这块屏幕里的点（左下角原点，和 NSView 一样）。
public struct Annotation: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case rect, arrow, pen, mosaic, text

        /// 画笔和马赛克是一笔一笔涂上去的：点不中、拖不动，只能撤销（照钉钉）
        public var isStroke: Bool { self == .pen || self == .mosaic }
    }

    public var kind: Kind
    /// rect / arrow：起点和终点；pen / mosaic：一笔经过的所有点；text：第一个点是位置
    public var points: [CGPoint]
    public var color: RGBA
    /// 线宽（点）。text 用作字号，mosaic 用作涂抹的宽度
    public var size: CGFloat
    public var text: String

    public init(kind: Kind, points: [CGPoint], color: RGBA, size: CGFloat, text: String = "") {
        self.kind = kind; self.points = points; self.color = color; self.size = size; self.text = text
    }

    /// 两点围成的框
    public var box: CGRect {
        guard let a = points.first else { return .null }
        let b = points.last ?? a
        return CGRect(x: min(a.x, b.x), y: min(a.y, b.y), width: abs(a.x - b.x), height: abs(a.y - b.y))
    }

    /// 选中、拖动用的外框（多留几点好点中）
    public var bounds: CGRect {
        switch kind {
        case .text:
            let s = Self.textSize(text, fontSize: size)
            let p = points.first ?? .zero
            return CGRect(x: p.x, y: p.y, width: s.width, height: s.height).insetBy(dx: -4, dy: -4)
        default:
            let xs = points.map(\.x), ys = points.map(\.y)
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return .null }
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).insetBy(dx: -max(size, 6), dy: -max(size, 6))
        }
    }

    /// 点在不在这个标注的「线」上（画图工具时用：方框只认边、箭头只认那条线，框里面照样能画新的）。
    /// 画笔、马赛克永远点不中；文字认整块字
    public func hit(_ p: CGPoint, tolerance t: CGFloat) -> Bool {
        let reach = t + size / 2
        switch kind {
        case .pen, .mosaic: return false
        case .text: return bounds.contains(p)
        case .rect:
            let outer = box.insetBy(dx: -reach, dy: -reach)
            let inner = box.insetBy(dx: reach, dy: reach)
            return outer.contains(p) && (inner.isNull || inner.isEmpty || !inner.contains(p))
        case .arrow:
            guard let a = points.first, let b = points.last else { return false }
            let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
            let u = len2 == 0 ? 0 : max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2))
            let head = max(12, size * 4.5) * 0.45        // 箭头头部比线粗
            return hypot(p.x - (a.x + u * dx), p.y - (a.y + u * dy)) <= reach + (u > 0.8 ? head : 0)
        }
    }

    public func moved(by d: CGVector) -> Annotation {
        var a = self
        a.points = points.map { CGPoint(x: $0.x + d.dx, y: $0.y + d.dy) }
        return a
    }

    /// 画得太小、等于没画（点一下就松手）
    public var isEmpty: Bool {
        switch kind {
        case .text: return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        case .pen: return points.count < 2
        case .mosaic: return points.isEmpty
        default: return box.width < 3 && box.height < 3
        }
    }

    static func font(_ size: CGFloat) -> CTFont { CTFontCreateWithName("PingFangSC-Semibold" as CFString, size, nil) }

    static func textSize(_ s: String, fontSize: CGFloat) -> CGSize {
        let lines = s.components(separatedBy: "\n")
        let font = font(fontSize)
        var w: CGFloat = 0
        for l in lines {
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: l, attributes: [kCTFontAttributeName as NSAttributedString.Key: font]))
            w = max(w, CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        }
        return CGSize(width: w, height: CGFloat(lines.count) * fontSize * 1.25)
    }
}

public struct RGBA: Equatable, Sendable {
    public var r, g, b, a: CGFloat
    public init(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) { self.r = r; self.g = g; self.b = b; self.a = a }
    public var cg: CGColor { CGColor(srgbRed: r, green: g, blue: b, alpha: a) }
    public static let red = RGBA(0.96, 0.23, 0.22), yellow = RGBA(1, 0.8, 0.1), green = RGBA(0.2, 0.78, 0.35)
    public static let blue = RGBA(0.1, 0.5, 1), white = RGBA(1, 1, 1), black = RGBA(0, 0, 0)
    public static let palette: [RGBA] = [.red, .yellow, .green, .blue, .white, .black]
}

/// 画标注、出图。屏幕上实时显示和最后出图用的是同一套画法，所见即所得。
public enum ScreenshotRenderer {
    /// 在 ctx 里画标注（ctx 坐标 = 屏幕里的点，左下角原点）。
    /// base：这块屏幕冻住的整张图；screenSize：这块屏幕的点大小（马赛克从 base 里取像素）
    public static func draw(_ list: [Annotation], in ctx: CGContext, base: CGImage, screenSize: CGSize) {
        for a in list { draw(a, in: ctx, base: base, screenSize: screenSize) }
    }

    public static func draw(_ a: Annotation, in ctx: CGContext, base: CGImage, screenSize: CGSize) {
        ctx.saveGState()
        defer { ctx.restoreGState() }
        ctx.setLineCap(.round)
        ctx.setLineJoin(.round)
        switch a.kind {
        case .rect:
            ctx.setStrokeColor(a.color.cg)
            ctx.setLineWidth(a.size)
            ctx.stroke(a.box)
        case .arrow:
            guard let p0 = a.points.first, let p1 = a.points.last else { return }
            drawArrow(from: p0, to: p1, width: a.size, color: a.color.cg, in: ctx)
        case .pen:
            guard a.points.count > 1 else { return }
            ctx.setStrokeColor(a.color.cg)
            ctx.setLineWidth(a.size)
            ctx.addLines(between: a.points)
            ctx.strokePath()
        case .mosaic:
            drawMosaicStroke(a.points, width: a.size, in: ctx, base: base, screenSize: screenSize)
        case .text:
            drawText(a.text, at: a.points.first ?? .zero, size: a.size, color: a.color.cg, in: ctx)
        }
    }

    static func drawArrow(from p0: CGPoint, to p1: CGPoint, width: CGFloat, color: CGColor, in ctx: CGContext) {
        let dx = p1.x - p0.x, dy = p1.y - p0.y
        let len = max(1, hypot(dx, dy))
        let ux = dx / len, uy = dy / len
        let head = min(len, max(12, width * 4.5))
        let base = CGPoint(x: p1.x - ux * head, y: p1.y - uy * head)
        let half = head * 0.45
        ctx.setStrokeColor(color)
        ctx.setFillColor(color)
        ctx.setLineWidth(width)
        ctx.move(to: p0); ctx.addLine(to: base); ctx.strokePath()
        ctx.move(to: p1)
        ctx.addLine(to: CGPoint(x: base.x - uy * half, y: base.y + ux * half))
        ctx.addLine(to: CGPoint(x: base.x + uy * half, y: base.y - ux * half))
        ctx.closePath()
        ctx.fillPath()
    }

    static func drawText(_ s: String, at p: CGPoint, size: CGFloat, color: CGColor, in ctx: CGContext) {
        let font = Annotation.font(size)
        let lines = s.components(separatedBy: "\n")
        ctx.textMatrix = .identity
        for (i, l) in lines.enumerated() {
            let attr = NSAttributedString(string: l, attributes: [kCTFontAttributeName as NSAttributedString.Key: font,
                                                                    kCTForegroundColorAttributeName as NSAttributedString.Key: color])
            let line = CTLineCreateWithAttributedString(attr)
            // p 是文字框的左下角；第一行在最上面
            let y = p.y + CGFloat(lines.count - 1 - i) * size * 1.25 + size * 0.25
            ctx.textPosition = CGPoint(x: p.x, y: y)
            CTLineDraw(line, ctx)
        }
    }

    /// 涂抹的马赛克：沿着这一笔（圆头、width 宽）只露出打了马赛克的原图
    static func drawMosaicStroke(_ pts: [CGPoint], width: CGFloat, in ctx: CGContext, base: CGImage, screenSize: CGSize) {
        guard let first = pts.first, width > 0 else { return }
        let area: CGPath
        if pts.count == 1 {
            area = CGPath(ellipseIn: CGRect(x: first.x - width / 2, y: first.y - width / 2, width: width, height: width), transform: nil)
        } else {
            let line = CGMutablePath()
            line.addLines(between: pts)
            area = line.copy(strokingWithWidth: width, lineCap: .round, lineJoin: .round, miterLimit: 10)
        }
        let full = CGRect(origin: .zero, size: screenSize)
        let box = area.boundingBoxOfPath.intersection(full)
        guard !box.isNull, box.width > 0, box.height > 0 else { return }
        // 方块对齐到整幅图的网格上，相邻几笔拼起来不会错位
        let block: CGFloat = 10
        let x0 = (box.minX / block).rounded(.down) * block, y0 = (box.minY / block).rounded(.down) * block
        let aligned = CGRect(x: x0, y: y0, width: ((box.maxX - x0) / block).rounded(.up) * block,
                             height: ((box.maxY - y0) / block).rounded(.up) * block).intersection(full)
        ctx.saveGState()
        ctx.addPath(area)
        ctx.clip()
        drawMosaic(aligned, in: ctx, base: base, screenSize: screenSize)
        ctx.restoreGState()
    }

    /// 马赛克：从原图里取这块，缩小再放大（不插值）
    static func drawMosaic(_ r: CGRect, in ctx: CGContext, base: CGImage, screenSize: CGSize) {
        guard r.width >= 2, r.height >= 2, screenSize.width > 0 else { return }
        let scale = CGFloat(base.width) / screenSize.width
        let px = CGRect(x: r.minX * scale, y: (screenSize.height - r.maxY) * scale, width: r.width * scale, height: r.height * scale).integral
        guard let piece = base.cropping(to: px) else { return }
        let block: CGFloat = 10
        let w = max(1, Int(r.width / block)), h = max(1, Int(r.height / block))
        guard let small = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
        small.interpolationQuality = .medium
        small.draw(piece, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let tiny = small.makeImage() else { return }
        ctx.saveGState()
        ctx.interpolationQuality = .none
        ctx.clip(to: r)
        ctx.draw(tiny, in: r)
        ctx.restoreGState()
    }

    /// 出图：按框裁原图（原像素），再画上标注。rect 是屏幕里的点
    public static func render(base: CGImage, screenSize: CGSize, rect: CGRect, annotations: [Annotation]) -> CGImage? {
        guard screenSize.width > 0 else { return nil }
        let scale = CGFloat(base.width) / screenSize.width
        let px = CGRect(x: rect.minX * scale, y: (screenSize.height - rect.maxY) * scale,
                        width: rect.width * scale, height: rect.height * scale).integral
        guard px.width >= 1, px.height >= 1, let piece = base.cropping(to: px) else { return nil }
        guard let ctx = CGContext(data: nil, width: piece.width, height: piece.height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: base.colorSpace ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.draw(piece, in: CGRect(x: 0, y: 0, width: piece.width, height: piece.height))
        if !annotations.isEmpty {
            ctx.scaleBy(x: CGFloat(piece.width) / rect.width, y: CGFloat(piece.height) / rect.height)
            ctx.translateBy(x: -rect.minX, y: -rect.minY)
            draw(annotations, in: ctx, base: base, screenSize: screenSize)
        }
        return ctx.makeImage()
    }
}
