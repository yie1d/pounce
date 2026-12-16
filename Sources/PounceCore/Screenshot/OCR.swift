import Foundation
import CoreGraphics
import Vision

/// 识字：系统自带的 Vision，在本机跑，不联网。中文优先。
public enum OCR {
    public static let languages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]

    /// 识别图里的字，按阅读顺序排成行（从上到下，同一行从左到右）。没有字返回空字符串
    public static func recognize(_ image: CGImage) async throws -> String {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.usesLanguageCorrection = true
                let supported = (try? req.supportedRecognitionLanguages()) ?? []
                req.recognitionLanguages = languages.filter { supported.contains($0) }
                do {
                    try VNImageRequestHandler(cgImage: image, options: [:]).perform([req])
                    cont.resume(returning: assemble(req.results ?? []))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// 碎片按行归并：竖直方向中心靠得近（不到半个字高）的算一行
    static func assemble(_ obs: [VNRecognizedTextObservation]) -> String {
        let frags = obs.compactMap { o -> (box: CGRect, text: String)? in
            guard let t = o.topCandidates(1).first?.string, !t.isEmpty else { return nil }
            return (o.boundingBox, t)
        }
        return assembleFragments(frags.map { ($0.box, $0.text) })
    }

    /// box 是 Vision 的归一化坐标（左下角原点）
    static func assembleFragments(_ frags: [(CGRect, String)]) -> String {
        let sorted = frags.sorted { $0.0.midY > $1.0.midY }
        var lines: [[(CGRect, String)]] = []
        for f in sorted {
            if let last = lines.last?.last, abs(last.0.midY - f.0.midY) < min(last.0.height, f.0.height) * 0.5 {
                lines[lines.count - 1].append(f)
            } else {
                lines.append([f])
            }
        }
        return lines.map { line in
            line.sorted { $0.0.minX < $1.0.minX }.map(\.1).joined(separator: " ")
        }.joined(separator: "\n")
    }
}
