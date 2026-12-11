import Foundation
import CoreServices

/// 读写锁：搜索并发读，写线程改的时候独占。
final class RWLock: @unchecked Sendable {
    private let l = UnsafeMutablePointer<pthread_rwlock_t>.allocate(capacity: 1)
    init() { pthread_rwlock_init(l, nil) }
    deinit { pthread_rwlock_destroy(l); l.deallocate() }
    func read<T>(_ body: () throws -> T) rethrows -> T { pthread_rwlock_rdlock(l); defer { pthread_rwlock_unlock(l) }; return try body() }
    func write<T>(_ body: () throws -> T) rethrows -> T { pthread_rwlock_wrlock(l); defer { pthread_rwlock_unlock(l) }; return try body() }
}

/// 文件索引：加载快照 / 首扫、FSEvents 增量、定时存盘、排除。
/// 所有改动都在 writer 队列上做；搜索在别的线程拿读锁。
public final class FileIndex: @unchecked Sendable {
    public struct BootInfo: Sendable {
        public var fromSnapshot: Bool
        public var loadMs: Double
        public var scanMs: Double
        public var reason: String     // 没用快照的原因
    }

    let writer = DispatchQueue(label: "pounce.files.writer", qos: .utility)
    private let lock = RWLock()
    private var store = FileStore()          // 写只在 writer 上，且持写锁
    private var rules: FileScanRules         // writer 上用
    private var watcher: FileWatcher?
    private var saveTimer: DispatchSourceTimer?
    private var lastEventId: UInt64 = 0
    private var dirty = false
    private var started = false

    private let state = NSLock()
    private var _scanning = false
    private var _ready = false
    private var _generation = 0

    public var snapshotPath: String { Paths.dataDir + "/files.idx" }
    public static var excludePath: String { Paths.dataDir + "/files-exclude.json" }
    /// 存盘间隔（秒）
    public var saveInterval: Double = 600

    public init(config: Config = Config()) {
        rules = FileScanRules(config: config, extraSkip: Self.loadExcludes())
    }

    public var isScanning: Bool { state.lock(); defer { state.unlock() }; return _scanning }
    public var isReady: Bool { state.lock(); defer { state.unlock() }; return _ready }
    /// 每次索引有变化加一（测试和 watch 用）
    public var generation: Int { state.lock(); defer { state.unlock() }; return _generation }
    private func setState(scanning: Bool? = nil, ready: Bool? = nil, bump: Bool = false) {
        state.lock()
        if let scanning { _scanning = scanning }
        if let ready { _ready = ready }
        if bump { _generation += 1 }
        state.unlock()
    }

    func read<T>(_ body: (FileStore) -> T) -> T { lock.read { body(store) } }

    /// 索引里有没有这个路径
    public func contains(path: String) -> Bool {
        read { s in s.resolve(FileScanRules.clean(path).precomposedStringWithCanonicalMapping).map { $0.rest.isEmpty } ?? false }
    }

    /// 所有没删的路径（调试用）
    public func allPaths() -> [String] {
        read { s in (0..<s.count).filter { !s.isDeleted($0) }.map { s.path($0) } }
    }

    public func stats() -> (files: Int, bytes: Int, scanning: Bool) {
        let (n, b) = read { ($0.liveCount, $0.bytes) }
        return (n, b, isScanning)
    }

    // MARK: 启动

    /// 后台启动：有对得上的快照就加载并回放 FSEvents，否则全量扫描。
    public func start() {
        writer.async { [self] in
            guard !started else { return }
            _ = boot()
            startSaveTimer()
        }
    }

    /// 同步启动（命令行用）。watch=false 时不开 FSEvents。
    public func startSync(watch: Bool = true) -> BootInfo {
        writer.sync { boot(watch: watch) }
    }

    /// 等 writer 队列上已排的活干完
    public func waitIdle() { writer.sync {} }

    private func boot(watch: Bool = true) -> BootInfo {
        started = true
        let t0 = DispatchTime.now().uptimeNanoseconds
        var reason = "没有快照"
        if FileManager.default.fileExists(atPath: snapshotPath) {
            do {
                let (s, meta) = try FileStore.load(from: snapshotPath)
                let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
                let uuid = rules.roots.first.map(FileWatcher.uuid) ?? ""
                if meta.fingerprint != rules.fingerprint { reason = "规则变了" }
                else if meta.osBuild != FileWatcher.osBuild { reason = "系统版本变了" }
                else if meta.uuid != uuid || uuid.isEmpty { reason = "FSEvents UUID 变了" }
                else if meta.lastEventId == 0 || meta.lastEventId > FileWatcher.currentEventId { reason = "eventId 对不上" }
                else {
                    lock.write { store = s }
                    lastEventId = meta.lastEventId
                    setState(ready: true, bump: true)
                    if watch { startWatcher(since: lastEventId) }
                    return BootInfo(fromSnapshot: true, loadMs: ms, scanMs: 0, reason: "")
                }
            } catch {
                reason = "快照读不了：\(error)"
                NSLog("Pounce: 文件索引快照读不了，重新扫描：%@", "\(error)")
            }
        }
        if watch { startWatcher(since: nil) }
        let ms = fullRescan()
        return BootInfo(fromSnapshot: false, loadMs: 0, scanMs: ms, reason: reason)
    }

    private func startWatcher(since: UInt64?) {
        watcher?.stop()
        var exclude = rules.skip
        let dd = Paths.dataDir
        if rules.roots.contains(where: { dd.hasPrefix($0 + "/") }) { exclude.insert(dd, at: 0) }
        watcher = FileWatcher(paths: rules.roots, since: since, exclude: exclude, queue: writer) { [weak self] evs in
            self?.handle(evs)
        }
        if watcher == nil { NSLog("Pounce: FSEvents 流开不了，文件改动不会自动更新") }
    }

    private func startSaveTimer() {
        let t = DispatchSource.makeTimerSource(queue: writer)
        t.schedule(deadline: .now() + saveInterval, repeating: saveInterval)
        t.setEventHandler { [weak self] in self?.saveIfDirty() }
        t.resume()
        saveTimer = t
    }

    /// 全量扫描（writer 上调用）。扫描期间的 FSEvents 回调排在 writer 队列后面，扫完再补上。
    @discardableResult
    private func fullRescan() -> Double {
        setState(scanning: true)
        let startId = FileWatcher.currentEventId
        let t0 = DispatchTime.now().uptimeNanoseconds
        let s = FileScanner.scanRoots(rules)
        let ms = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6
        lock.write { store = s }
        lastEventId = startId
        dirty = true
        setState(scanning: false, ready: true, bump: true)
        saveIfDirty()
        return ms
    }

    // MARK: 对外操作

    public func rescan() { writer.async { [self] in fullRescan() } }

    /// 配置变了：规则不同就重扫
    public func update(config: Config) {
        let r = FileScanRules(config: config, extraSkip: Self.loadExcludes())
        writer.async { [self] in
            guard r != rules else { return }
            let rootsChanged = r.roots != rules.roots || r.skip != rules.skip
            rules = r
            guard started else { return }
            if rootsChanged { startWatcher(since: nil) }
            fullRescan()
        }
    }

    /// 从索引排除：记进 files-exclude.json，马上把子树删掉
    public func exclude(path: String) {
        let p = FileScanRules.clean(path)
        writer.async { [self] in
            var list = Self.loadExcludes()
            if !list.contains(p) {
                list.append(p)
                Self.saveExcludes(list)
            }
            rules.skip.append(p)
            if let (idx, rest) = store.resolve(p), rest.isEmpty, store.flags[Int(idx)] & FileFlag.root == 0 {
                lock.write { store.markDeleted(Int(idx)); store.sweep(from: Int(idx)) }
                dirty = true
                setState(bump: true)
            }
        }
    }

    public static func loadExcludes() -> [String] {
        guard let d = FileManager.default.contents(atPath: excludePath),
              let a = try? JSONSerialization.jsonObject(with: d) as? [String] else { return [] }
        return a
    }

    static func saveExcludes(_ list: [String]) {
        Paths.ensure(Paths.dataDir)
        guard let d = try? JSONSerialization.data(withJSONObject: list, options: [.prettyPrinted]) else { return }
        do { try d.write(to: URL(fileURLWithPath: excludePath), options: .atomic) }
        catch { NSLog("Pounce: 写排除列表失败：%@", "\(error)") }
    }

    /// 退出时调用：正在全量扫描就不存（下次重扫）
    public func saveNow() {
        if isScanning { return }
        writer.sync { saveIfDirty() }
    }

    private func saveIfDirty() {
        guard dirty else { return }
        Paths.ensure(Paths.dataDir)
        let meta = FileSnapshotMeta(lastEventId: lastEventId, fingerprint: rules.fingerprint,
                                    uuid: rules.roots.first.map(FileWatcher.uuid) ?? "", osBuild: FileWatcher.osBuild)
        do {
            try store.save(to: snapshotPath, meta: meta)   // writer 上读不用锁
            dirty = false
        } catch {
            NSLog("Pounce: 文件索引存盘失败：%@", "\(error)")
        }
    }

    // MARK: 增量

    static let fMustScan: UInt32 = 0x1, fUserDropped: UInt32 = 0x2, fKernelDropped: UInt32 = 0x4
    static let fIdsWrapped: UInt32 = 0x8, fHistoryDone: UInt32 = 0x10, fRootChanged: UInt32 = 0x20

    /// 处理一批事件（writer 上）。事件只当提示，lstat 为准。
    func handle(_ events: [FileWatcher.Event]) {
        var full = false
        var paths = Set<String>(), subtrees = Set<String>()
        var maxId = lastEventId
        for e in events {
            if e.id > maxId { maxId = e.id }
            if e.flags & Self.fHistoryDone != 0 { continue }
            if e.flags & (Self.fIdsWrapped | Self.fRootChanged) != 0 { full = true; continue }
            var p = e.path.precomposedStringWithCanonicalMapping
            while p.count > 1 && p.hasSuffix("/") { p.removeLast() }
            if e.flags & (Self.fMustScan | Self.fUserDropped | Self.fKernelDropped) != 0 {
                if rules.roots.contains(where: { $0 == p || $0.hasPrefix(p + "/") || p == "/" }) { full = true }
                else { subtrees.insert(p) }
                continue
            }
            paths.insert(p)
        }
        if full {
            NSLog("Pounce: FSEvents 丢了根目录的事件，全量重扫")
            fullRescan()
            return
        }
        var minDeleted = Int.max
        var changed = false
        for p in subtrees.sorted() { changed = apply(p, rescan: true, minDeleted: &minDeleted) || changed }
        for p in paths.sorted() { changed = apply(p, rescan: false, minDeleted: &minDeleted) || changed }
        if minDeleted != Int.max { lock.write { store.sweep(from: minDeleted) } }
        if store.deletedCount > store.count / 10, store.count > 1000 {
            let c = store.compacted()
            lock.write { store = c }
        }
        if changed || maxId != lastEventId { dirty = true }
        lastEventId = maxId
        if changed { setState(bump: true) }
    }

    /// 对一个路径对账。返回有没有改索引。
    private func apply(_ p: String, rescan: Bool, minDeleted: inout Int) -> Bool {
        if rules.isSkipped(p) { return false }
        guard let (idx0, rest) = store.resolve(p) else { return false }
        let idx = Int(idx0)
        let f = store.flags[idx]
        // 上级只记本身（依赖目录、包等）：里面的改动不管
        if !rest.isEmpty && (f & FileFlag.noDescend != 0 || f & FileFlag.dir == 0) { return false }
        var st = stat()
        if lstat(p, &st) != 0 {
            let err = errno
            // 权限错保持原样；只有确实不存在才删
            guard err == ENOENT || err == ENOTDIR, rest.isEmpty, f & FileFlag.root == 0 else { return false }
            deleteEntry(idx, minDeleted: &minDeleted)
            return true
        }
        if rest.isEmpty {
            if f & FileFlag.root != 0 { return false }
            let isDir = (st.st_mode & S_IFMT) == S_IFDIR
            let wasDir = f & FileFlag.dir != 0
            if isDir != wasDir || (rescan && isDir && f & FileFlag.noDescend == 0) {
                let pi = store.parent[idx]
                let parentPath = store.path(Int(pi))
                deleteEntry(idx, minDeleted: &minDeleted)
                insertSubtree(p, parent: pi, parentPath: parentPath)
            } else {
                let m = FileScanner.clamp(st.st_mtimespec.tv_sec)
                let s = isDir ? 0 : FileScanner.clamp64(UInt64(max(0, st.st_size)))
                lock.write { store.mtime[idx] = m; store.size[idx] = s }
            }
            return true
        }
        // 新条目：从第一个没找到的段开始扫
        let parentPath = store.path(idx)
        insertSubtree(parentPath + "/" + rest[0], parent: idx0, parentPath: parentPath)
        return true
    }

    private func deleteEntry(_ idx: Int, minDeleted: inout Int) {
        let isGit = store.nameBytes(idx).elementsEqual(".git".utf8)
        let pi = store.parent[idx]
        lock.write {
            store.markDeleted(idx)
            if isGit, pi != FileStore.none { store.flags[Int(pi)] &= ~FileFlag.repo }
        }
        minDeleted = min(minDeleted, idx)
    }

    private func insertSubtree(_ path: String, parent pi: UInt32, parentPath: String) {
        var pst = stat()
        guard lstat(parentPath, &pst) == 0 else { return }
        let pf = store.flags[Int(pi)]
        guard let sub = FileScanner.scanSubtree(path, parentDev: pst.st_dev, parentHidden: pf & FileFlag.hidden != 0, rules: rules)
        else { return }
        let name = Array((path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping.utf8)
        let isGit = name.elementsEqual(".git".utf8) && rules.inRepoRoot(parentPath)
        lock.write {
            // 同名旧条目（比如漏删的）先删掉，避免重复
            if let old = store.lookup(parent: pi, name: name) { store.markDeleted(Int(old)); store.sweep(from: Int(old)) }
            store.merge(sub, under: pi, rootName: name, rootFlags: sub.flags[0])
            if isGit { store.flags[Int(pi)] |= FileFlag.repo }
        }
    }
}
