import Foundation
import CoreGraphics
import CoreText

/// 截图上的一个标注。坐标是这块屏幕里的点（左下角原点，和 NSView 一样）。
public struct Annotation: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case rect, arrow, pen, highlight, mosaic, text, number
    }

    public var kind: Kind
    /// rect / arrow / mosaic：起点和终点；pen / highlight：所有点；text / number：第一个点是位置
    public var points: [CGPoint]
    public var color: RGBA
    /// 线宽（点）。text 用作字号，number 用作圆的半径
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
        case .number:
            let p = points.first ?? .zero
            return CGRect(x: p.x - size, y: p.y - size, width: size * 2, height: size * 2).insetBy(dx: -2, dy: -2)
        default:
            let xs = points.map(\.x), ys = points.map(\.y)
            guard let x0 = xs.min(), let x1 = xs.max(), let y0 = ys.min(), let y1 = ys.max() else { return .null }
            return CGRect(x: x0, y: y0, width: x1 - x0, height: y1 - y0).insetBy(dx: -max(size, 6), dy: -max(size, 6))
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
        case .number: return false
        case .pen, .highlight: return points.count < 2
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
        case .pen, .highlight:
            guard a.points.count > 1 else { return }
            var c = a.color
            if a.kind == .highlight { c.a = 0.4; ctx.setBlendMode(.multiply) }
            ctx.setStrokeColor(c.cg)
            ctx.setLineWidth(a.kind == .highlight ? a.size * 4 : a.size)
            ctx.addLines(between: a.points)
            ctx.strokePath()
        case .mosaic:
            drawMosaic(a.box, in: ctx, base: base, screenSize: screenSize)
        case .text:
            drawText(a.text, at: a.points.first ?? .zero, size: a.size, color: a.color.cg, in: ctx)
        case .number:
            let p = a.points.first ?? .zero
            let r = a.size
            ctx.setFillColor(a.color.cg)
            ctx.fillEllipse(in: CGRect(x: p.x - r, y: p.y - r, width: r * 2, height: r * 2))
            let fg = (a.color == .white || a.color == .yellow) ? RGBA.black.cg : RGBA.white.cg
            let s = Annotation.textSize(a.text, fontSize: r * 1.1)
            drawText(a.text, at: CGPoint(x: p.x - s.width / 2, y: p.y - r * 1.1 * 0.62), size: r * 1.1, color: fg, in: ctx)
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
