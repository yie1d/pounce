import AppKit
import PounceCore

/// 监听系统剪贴板：每 0.8 s 看一次 changeCount，变了才读内容，存库放后台。
/// 只依赖 AppKit + PounceCore（scratch 里的验证程序直接拿这个文件编译）。
@MainActor
final class ClipboardMonitor {
    let pasteboard: NSPasteboard
    let provider: ClipboardProvider
    /// 存完一条（新加或挪到最上面）后在主线程回调
    var onChange: (@MainActor (ClipboardRecorder.Result) -> Void)?
    /// 每次读完（包括跳过的）都回调，验证程序用
    var onResult: (@MainActor (ClipboardRecorder.Result) -> Void)?
    var isPaused: () -> Bool = { false }

    private var timer: Timer?
    private(set) var lastChangeCount: Int
    private var suspendCount = 0
    /// Pounce 自己写的内容。向日葵等剪贴板同步工具会在约 1 s 后把同样的内容再写一遍（changeCount 又变），
    /// 只看 changeCount 会把回写记成新的一条，所以再按内容认一次；看到别的内容就清掉。
    /// shortcut: 清掉之前用户自己再复制一模一样的内容也不记；真碰到再加时间窗口。
    private var ownFingerprint: String?
    private let queue = DispatchQueue(label: "pounce.clipboard.record", qos: .utility)

    init(provider: ClipboardProvider, pasteboard: NSPasteboard = .general) {
        self.provider = provider
        self.pasteboard = pasteboard
        lastChangeCount = pasteboard.changeCount
    }

    func start(interval: TimeInterval = 0.8) {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount   // 启动前的内容不记
        let t = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        t.tolerance = 0.1
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    /// 可嵌套。恢复到 0 时跳过期间的所有变化。
    func suspend() { suspendCount += 1 }
    func resume() {
        suspendCount = max(0, suspendCount - 1)
        if suspendCount == 0 { skipCurrent() }
    }

    /// Pounce 自己刚写了剪贴板：这次变化不记，别的程序回写同样的内容也不记
    func skipCurrent() {
        lastChangeCount = pasteboard.changeCount
        ownFingerprint = Self.fingerprint(read())
    }

    /// 内容指纹：文件看路径，图片看数据，文字看原文
    static func fingerprint(_ c: ClipboardContent) -> String? {
        if !c.filePaths.isEmpty { return "file:" + c.filePaths.joined(separator: "\n") }
        if let d = c.imageData { return "image:" + ClipText.hash(d) }
        return c.string.map { "text:" + $0 }
    }

    /// 看一次。变了就读内容、交给后台存。
    func poll() {
        guard suspendCount == 0 else { return }
        let cc = pasteboard.changeCount
        guard cc != lastChangeCount else { return }
        lastChangeCount = cc
        if isPaused() { onResult?(.skipped(.paused)); return }
        let content = read()
        if let own = ownFingerprint {
            if Self.fingerprint(content) == own { onResult?(.skipped(.own)); return }
            ownFingerprint = nil
        }
        let provider = self.provider
        queue.async {
            let r = provider.record(content)
            if case .failed = r { NSLog("Pounce: 剪贴板记录失败") }   // 不打印内容
            DispatchQueue.main.async {
                MainActor.assumeIsolated { [weak self] in
                    guard let self else { return }
                    self.onResult?(r)
                    if case .stored(let a) = r, a != .duplicate { self.onChange?(r) }
                }
            }
        }
    }

    /// 读出这次剪贴板内容。有不要记标记时不读正文。
    func read() -> ClipboardContent {
        let pb = pasteboard
        let types = (pb.types ?? []).map(\.rawValue)
        let fa = NSWorkspace.shared.frontmostApplication
        let front = fa.map { ClipSource(name: $0.localizedName, bundleID: $0.bundleIdentifier) }
        var declared: ClipSource?
        if let id = pb.string(forType: .init(ClipboardFilter.sourceType))?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty {
            let app = NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == id }
            declared = ClipSource(name: app?.localizedName ?? id, bundleID: id)
        }
        var c = ClipboardContent(types: types, front: front, declared: declared)
        if ClipboardFilter.hasIgnoredMarker(types) { return c }
        let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        c.filePaths = urls.filter(\.isFileURL).map { $0.standardizedFileURL.path }
        if c.filePaths.isEmpty { c.imageData = Self.imageData(pb) }
        if c.filePaths.isEmpty, c.imageData == nil { c.string = pb.string(forType: .string) }
        return c
    }

    static let imageTypes: [NSPasteboard.PasteboardType] = [
        .png, .tiff, .init("public.jpeg"), .init("public.heic"), .init("public.heif"), .init("com.adobe.pdf"),
    ]

    static func imageData(_ pb: NSPasteboard) -> Data? {
        for t in imageTypes { if let d = pb.data(forType: t) { return d } }
        return nil
    }
}
