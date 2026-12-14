import Foundation
import CCore

/// 扫描规则（design §5.1）。
public struct FileScanRules: Sendable, Equatable {
    public var roots: [String]
    public var skip: [String]            // 完整路径：不进、也不记
    public var recordOnly: Set<String>   // 名字：只记目录本身
    public var indexHidden: Bool
    public var repoRoots: [String]

    /// 包：只记包本身
    static let packageExts: Set<String> = ["app", "framework", "bundle", "plugin", "kext", "appex", "xpc", "photoslibrary",
                                           "musiclibrary", "xcarchive", "xcodeproj", "xcworkspace", "playground", "rtfd",
                                           "pages", "numbers", "key", "imovielibrary", "tvlibrary", "photoboothlibrary"]

    public init(roots: [String], skip: [String], recordOnly: [String], indexHidden: Bool, repoRoots: [String]) {
        self.roots = roots.map(Self.clean)
        self.skip = skip.map(Self.clean)
        self.recordOnly = Set(recordOnly)
        self.indexHidden = indexHidden
        self.repoRoots = repoRoots.map(Self.clean)
    }

    public init(config: Config, extraSkip: [String] = []) {
        self.init(roots: config.fileRoots, skip: config.fileSkip + extraSkip, recordOnly: config.recordOnly,
                  indexHidden: config.indexHidden, repoRoots: config.repoRoots)
    }

    static func clean(_ p: String) -> String {
        var s = Paths.expand(p)
        while s.count > 1 && s.hasSuffix("/") { s.removeLast() }
        return s
    }

    /// 规则指纹：变了就不能用旧快照
    public var fingerprint: UInt64 {
        let s = [roots.joined(separator: "\u{1}"), skip.sorted().joined(separator: "\u{1}"),
                 recordOnly.sorted().joined(separator: "\u{1}"), indexHidden ? "h" : "", repoRoots.joined(separator: "\u{1}"), "v1"]
            .joined(separator: "\u{2}")
        var h: UInt64 = 0xcbf29ce484222325
        for b in s.utf8 { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }

    func isSkipped(_ path: String) -> Bool {
        skip.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    func inRepoRoot(_ path: String) -> Bool {
        repoRoots.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    var skipNames: Set<String> { Set(skip.map { ($0 as NSString).lastPathComponent }) }
}

/// 名字转成要存的字节：NFC。
func nfcBytes(_ p: UnsafePointer<CChar>, _ len: Int) -> [UInt8] {
    let raw = UnsafeBufferPointer(start: UnsafeRawPointer(p).assumingMemoryBound(to: UInt8.self), count: len)
    if !raw.contains(where: { $0 >= 0x80 }) { return Array(raw) }
    let s = String(decoding: raw, as: UTF8.self)
    return Array(s.precomposedStringWithCanonicalMapping.utf8)
}

/// 并行扫描（最多 8 线程，共享目录任务栈），结果写进一个新的 FileStore。
enum FileScanner {
    static let SF_DATALESS: UInt32 = 0x4000_0000
    static let UF_HIDDEN: UInt32 = 0x8000

    struct Task { let path: String; let idx: UInt32; let dev: Int32; let hidden: Bool; let inRepo: Bool }

    /// 一条目录项分到哪类（扫描和增量更新共用）
    static func classify(name: [UInt8], type: UInt8, dev: Int32, parentDev: Int32, bsdFlags: UInt32,
                         parentHidden: Bool, rules: FileScanRules) -> (flags: UInt8, descend: Bool)? {
        let ownHidden = name.first == 46 || bsdFlags & UF_HIDDEN != 0
        if ownHidden && !rules.indexHidden { return nil }
        var f: UInt8 = (parentHidden || ownHidden) ? FileFlag.hidden : 0
        var descend = false
        switch type {
        case 1:
            f |= FileFlag.dir
            let s = String(decoding: name, as: UTF8.self)
            let ext = (s as NSString).pathExtension.lowercased()
            if !ext.isEmpty, FileScanRules.packageExts.contains(ext) { f |= FileFlag.package | FileFlag.noDescend }
            else if rules.recordOnly.contains(s) || dev != parentDev || bsdFlags & SF_DATALESS != 0 { f |= FileFlag.noDescend }
            else { descend = true }
        case 2: f |= FileFlag.link
        default: break
        }
        return (f, descend)
    }

    /// 扫多个根，每个根是一条 root 条目（名字是完整路径）。
    static func scanRoots(_ rules: FileScanRules, cancel: CancelToken? = nil) -> FileStore {
        let store = FileStore(capacity: 1 << 20)
        var tasks: [Task] = []
        for r in rules.roots where !rules.isSkipped(r) {
            var st = stat()
            guard lstat(r, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else { continue }
            let idx = store.append(name: Array(r.utf8), parent: FileStore.none, mtime: clamp(st.st_mtimespec.tv_sec),
                                   size: 0, flags: FileFlag.root | FileFlag.dir)
            tasks.append(Task(path: r, idx: idx, dev: st.st_dev, hidden: false, inRepo: rules.inRepoRoot(r)))
        }
        run(tasks, into: store, rules: rules, cancel: cancel)
        return store
    }

    /// 扫一个子树（增量更新用）。下标 0 是 path 本身，名字是完整路径。
    /// 返回 nil：路径不存在或按规则不收。
    static func scanSubtree(_ path: String, parentDev: Int32, parentHidden: Bool, rules: FileScanRules) -> FileStore? {
        var st = stat()
        guard lstat(path, &st) == 0, !rules.isSkipped(path) else { return nil }
        let name = Array((path as NSString).lastPathComponent.precomposedStringWithCanonicalMapping.utf8)
        let mode = st.st_mode & S_IFMT
        let type: UInt8 = mode == S_IFDIR ? 1 : mode == S_IFLNK ? 2 : mode == S_IFREG ? 0 : 3
        guard name != Array(".DS_Store".utf8),
              let c = classify(name: name, type: type, dev: st.st_dev, parentDev: parentDev, bsdFlags: st.st_flags,
                               parentHidden: parentHidden, rules: rules) else { return nil }
        let store = FileStore()
        let idx = store.append(name: Array(path.utf8), parent: FileStore.none, mtime: clamp(st.st_mtimespec.tv_sec),
                               size: clamp64(UInt64(max(0, st.st_size))), flags: c.flags)
        if c.descend {
            run([Task(path: path, idx: idx, dev: st.st_dev, hidden: c.flags & FileFlag.hidden != 0, inRepo: rules.inRepoRoot(path))],
                into: store, rules: rules, cancel: nil)
        }
        return store
    }

    static func clamp(_ t: Int) -> UInt32 { UInt32(clamping: max(0, t)) }
    static func clamp64(_ v: UInt64) -> UInt32 { UInt32(clamping: v) }

    struct Found { var name: [UInt8]; var flags: UInt8; var mtime: UInt32; var size: UInt32; var descend: Bool; var dev: Int32 }

    static func run(_ initial: [Task], into store: FileStore, rules: FileScanRules, cancel: CancelToken?) {
        let cond = NSCondition()
        var stack = initial
        var active = 0
        let threads = max(1, min(8, ProcessInfo.processInfo.activeProcessorCount))
        let skipNames = rules.skipNames
        let dsStore = Array(".DS_Store".utf8)
        let gitName = Array(".git".utf8)

        DispatchQueue.concurrentPerform(iterations: threads) { _ in
            let bufSize = 256 * 1024
            let buf = UnsafeMutableRawPointer.allocate(byteCount: bufSize, alignment: 16)
            let cap = 8192
            let ents = UnsafeMutablePointer<sou_dirent>.allocate(capacity: cap)
            defer { buf.deallocate(); ents.deallocate() }
            var found: [Found] = []
            while true {
                cond.lock()
                while stack.isEmpty && active > 0 { cond.wait() }
                if stack.isEmpty || cancel?.isCancelled == true { cond.broadcast(); cond.unlock(); return }
                let t = stack.removeLast()
                active += 1
                cond.unlock()

                found.removeAll(keepingCapacity: true)
                var hasGit = false
                let fd = open(t.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                if fd >= 0 {
                    while true {
                        let n = sou_read_dir(fd, buf, bufSize, ents, Int32(cap))
                        if n <= 0 { break }   // 0 读完；-1 权限等错误：保留已读到的
                        for k in 0..<Int(n) {
                            let e = ents[k]
                            guard e.error == 0, let np = e.name, e.name_len > 0 else { continue }
                            let name = nfcBytes(np, Int(e.name_len))
                            if name == dsStore { continue }
                            if name == gitName { hasGit = true }
                            if !skipNames.isEmpty, skipNames.contains(String(decoding: name, as: UTF8.self)),
                               rules.isSkipped(t.path + "/" + String(decoding: name, as: UTF8.self)) { continue }
                            guard let c = classify(name: name, type: e.type, dev: e.dev, parentDev: t.dev, bsdFlags: e.bsd_flags,
                                                   parentHidden: t.hidden, rules: rules) else { continue }
                            found.append(Found(name: name, flags: c.flags, mtime: clamp(Int(e.mtime)),
                                               size: c.flags & FileFlag.dir != 0 ? 0 : clamp64(e.size), descend: c.descend, dev: e.dev))
                        }
                    }
                    close(fd)
                }
                // 子任务的路径在锁外拼
                var childPaths: [String?] = []
                childPaths.reserveCapacity(found.count)
                for f in found { childPaths.append(f.descend ? t.path + "/" + String(decoding: f.name, as: UTF8.self) : nil) }

                cond.lock()
                if hasGit && t.inRepo { store.flags[Int(t.idx)] |= FileFlag.repo }
                for (k, f) in found.enumerated() {
                    let idx = store.append(name: f.name, parent: t.idx, mtime: f.mtime, size: f.size, flags: f.flags)
                    if let cp = childPaths[k] {
                        stack.append(Task(path: cp, idx: idx, dev: f.dev, hidden: f.flags & FileFlag.hidden != 0,
                                          inRepo: t.inRepo || rules.inRepoRoot(cp)))
                    }
                }
                active -= 1
                cond.broadcast()
                cond.unlock()
            }
        }
    }
}
