import AppKit
import PounceCore

/// 文件索引的外壳侧入口（启动、重建、排除）。索引本体在 PounceCore/FileIndex。
@MainActor
final class FilesFeature {
    private var index: FileIndex?
    private var terminateObserver: NSObjectProtocol?

    /// 后台加载快照（对得上就回放 FSEvents），否则全量扫描；之后 FSEvents 增量、每 10 分钟有改动就存盘。
    func start(engine: Engine) {
        guard engine.config.isEnabled("files"), let fp = engine.provider(FilesProvider.self) else { return }
        index = fp.index
        fp.index.start()
        // 退出时存盘
        terminateObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                                                   object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.index?.saveNow() }
        }
    }

    func reindex() { index?.rescan() }

    /// 从索引排除：写进 Paths.dataDir/files-exclude.json（扫描时和配置里的 files.skip 合在一起用），马上从索引删掉。
    func exclude(path: String) { index?.exclude(path: path) }

    /// 设置页显示：收了多少文件、占多少内存（字节）、是否正在扫描
    func stats() -> (files: Int, bytes: Int, scanning: Bool) { index?.stats() ?? (0, 0, false) }
}
