import Foundation
import CCore

/// 条目标记（flags 列）。
public enum FileFlag {
    public static let dir: UInt8 = 1
    public static let link: UInt8 = 2
    public static let hidden: UInt8 = 4        // 自己或某个上级是隐藏的
    public static let deleted: UInt8 = 8       // 墓碑
    public static let noDescend: UInt8 = 16    // 只记本身：依赖目录、包、iCloud 占位、别的设备
    public static let repo: UInt8 = 32
    public static let root: UInt8 = 64         // 扫描根，名字是完整路径，不参与搜索
    public static let package: UInt8 = 128     // .app 等包
}

/// 文件索引的内存结构，按列存（design §5.3）。
/// 完整路径不存，沿 parent 往上拼；保证 parent[i] < i。
/// 不加锁：由 FileIndex 管读写。
final class FileStore {
    static let none = UInt32.max

    var nameOff: [UInt32] = [0]   // n+1 项，names 和 folded 共用（小写只折 ASCII，长度不变）
    var names: [UInt8] = []       // NFC 原文，每个后面一个 0
    var folded: [UInt8] = []      // ASCII 小写副本
    var parent: [UInt32] = []
    var mtime: [UInt32] = []
    var size: [UInt32] = []
    var flags: [UInt8] = []
    var bag: [UInt64] = []
    /// (parent, name) → 下标，开放寻址，空位 = none
    var table: [UInt32] = []
    var deletedCount = 0
    var roots: [UInt32] = []

    var count: Int { parent.count }
    var liveCount: Int { count - deletedCount }

    init(capacity: Int = 0) {
        if capacity > 0 {
            nameOff.reserveCapacity(capacity + 1); parent.reserveCapacity(capacity)
            mtime.reserveCapacity(capacity); size.reserveCapacity(capacity)
            flags.reserveCapacity(capacity); bag.reserveCapacity(capacity)
            names.reserveCapacity(capacity * 24); folded.reserveCapacity(capacity * 24)
        }
        table = [UInt32](repeating: Self.none, count: 1024)
    }

    /// 估算占用字节（设置页显示）
    var bytes: Int {
        nameOff.capacity * 4 + names.capacity + folded.capacity + parent.capacity * 4 + mtime.capacity * 4
            + size.capacity * 4 + flags.capacity + bag.capacity * 8 + table.capacity * 4
    }

    // MARK: 增

    @discardableResult
    func append(name: UnsafeBufferPointer<UInt8>, parent p: UInt32, mtime m: UInt32, size s: UInt32, flags f: UInt8) -> UInt32 {
        let idx = UInt32(count)
        names.append(contentsOf: name); names.append(0)
        var b: UInt64 = 0
        for c in name {
            let l = (c >= 65 && c <= 90) ? c + 32 : c
            folded.append(l)
        }
        folded.append(0)
        let start = Int(nameOff[count])
        folded.withUnsafeBufferPointer { fb in b = sou_bag(fb.baseAddress! + start, name.count) }
        nameOff.append(UInt32(names.count))
        parent.append(p); mtime.append(m); size.append(s); flags.append(f); bag.append(b)
        if f & FileFlag.root != 0 { roots.append(idx) }
        insertTable(idx)
        return idx
    }

    @discardableResult
    func append(name: [UInt8], parent p: UInt32, mtime m: UInt32, size s: UInt32, flags f: UInt8) -> UInt32 {
        name.withUnsafeBufferPointer { append(name: $0, parent: p, mtime: m, size: s, flags: f) }
    }

    // MARK: 查

    func nameRange(_ i: Int) -> Range<Int> { Int(nameOff[i])..<(Int(nameOff[i + 1]) - 1) }
    func nameBytes(_ i: Int) -> ArraySlice<UInt8> { names[nameRange(i)] }
    func name(_ i: Int) -> String { String(decoding: nameBytes(i), as: UTF8.self) }
    func isDeleted(_ i: Int) -> Bool { flags[i] & FileFlag.deleted != 0 }

    /// 完整路径（沿 parent 往上拼）
    func path(_ i: Int) -> String {
        var comps: [String] = []
        var j = i
        while true {
            comps.append(name(j))
            if flags[j] & FileFlag.root != 0 || parent[j] == Self.none { break }
            j = Int(parent[j])
        }
        return comps.reversed().joined(separator: "/")
    }

    /// 小写的完整路径字节（多词查询查路径用）
    func foldedPath(_ i: Int) -> [UInt8] {
        var parts: [ArraySlice<UInt8>] = []
        var j = i
        while true {
            parts.append(folded[nameRange(j)])
            if flags[j] & FileFlag.root != 0 || parent[j] == Self.none { break }
            j = Int(parent[j])
        }
        var out: [UInt8] = []
        for (k, p) in parts.reversed().enumerated() { if k > 0 { out.append(47) }; out.append(contentsOf: p) }
        return out
    }

    private func slot(for hash: UInt64, cap: Int) -> Int { Int(hash & UInt64(cap - 1)) }

    private func hashOf(_ i: Int) -> UInt64 {
        let r = nameRange(i)
        return names.withUnsafeBufferPointer { sou_entry_hash(parent[i], $0.baseAddress! + r.lowerBound, r.count) }
    }

    private func insertTable(_ idx: UInt32) {
        if (count + 1) * 10 > table.count * 7 { rebuildTable(capacity: table.count * 2); return }
        var s = slot(for: hashOf(Int(idx)), cap: table.count)
        while table[s] != Self.none { s = (s + 1) & (table.count - 1) }
        table[s] = idx
    }

    func rebuildTable(capacity: Int? = nil) {
        var cap = 1024
        let need = capacity ?? (count * 10 / 7 + 1)
        while cap < need || cap * 7 < count * 10 { cap <<= 1 }
        var t = [UInt32](repeating: Self.none, count: cap)
        let mask = cap - 1
        names.withUnsafeBufferPointer { nb in
            for i in 0..<count {
                let r = nameRange(i)
                var s = Int(sou_entry_hash(parent[i], nb.baseAddress! + r.lowerBound, r.count) & UInt64(mask))
                while t[s] != Self.none { s = (s + 1) & mask }
                t[s] = UInt32(i)
            }
        }
        table = t
    }

    /// 按 (parent, 名字) 找没删的条目
    func lookup(parent p: UInt32, name: [UInt8]) -> UInt32? {
        let h = name.withUnsafeBufferPointer { sou_entry_hash(p, $0.baseAddress, $0.count) }
        var s = slot(for: h, cap: table.count)
        while table[s] != Self.none {
            let i = Int(table[s])
            if parent[i] == p, !isDeleted(i), nameBytes(i).elementsEqual(name) { return UInt32(i) }
            s = (s + 1) & (table.count - 1)
        }
        return nil
    }

    /// 路径 → (最深的已索引条目, 剩下没找到的段)。不在任何根下返回 nil。
    func resolve(_ path: String) -> (idx: UInt32, rest: [String])? {
        for r in roots where !isDeleted(Int(r)) {
            let rp = name(Int(r))
            guard path == rp || path.hasPrefix(rp + "/") else { continue }
            let comps = path.dropFirst(rp.count).split(separator: "/").map(String.init)
            var cur = r
            for (k, c) in comps.enumerated() {
                guard let next = lookup(parent: cur, name: Array(c.utf8)) else { return (cur, Array(comps[k...])) }
                cur = next
            }
            return (cur, [])
        }
        return nil
    }

    // MARK: 删

    func markDeleted(_ i: Int) {
        guard !isDeleted(i) else { return }
        flags[i] |= FileFlag.deleted
        deletedCount += 1
    }

    /// 上级删了的跟着删（parent < 下标，一遍就够）
    func sweep(from start: Int) {
        guard start < count else { return }
        for j in (start + 1)..<count where !isDeleted(j) {
            let p = parent[j]
            if p != Self.none, isDeleted(Int(p)) { flags[j] |= FileFlag.deleted; deletedCount += 1 }
        }
    }

    /// 去掉墓碑，生成新的
    func compacted() -> FileStore {
        let out = FileStore(capacity: liveCount)
        var map = [UInt32](repeating: Self.none, count: count)
        names.withUnsafeBufferPointer { nb in
            for i in 0..<count where !isDeleted(i) {
                let p = parent[i]
                let np = p == Self.none ? Self.none : map[Int(p)]
                if p != Self.none && np == Self.none { continue }
                let r = nameRange(i)
                map[i] = out.append(name: UnsafeBufferPointer(rebasing: nb[r]), parent: np, mtime: mtime[i], size: size[i], flags: flags[i])
            }
        }
        return out
    }

    /// 把另一次扫描的结果（子树，下标 0 是它的根）挂到 p 下面
    func merge(_ sub: FileStore, under p: UInt32, rootName: [UInt8], rootFlags: UInt8) {
        guard sub.count > 0 else { return }
        var map = [UInt32](repeating: Self.none, count: sub.count)
        map[0] = append(name: rootName, parent: p, mtime: sub.mtime[0], size: sub.size[0], flags: rootFlags)
        sub.names.withUnsafeBufferPointer { nb in
            for j in 1..<sub.count {
                let r = sub.nameRange(j)
                map[j] = append(name: UnsafeBufferPointer(rebasing: nb[r]), parent: map[Int(sub.parent[j])],
                                mtime: sub.mtime[j], size: sub.size[j], flags: sub.flags[j])
            }
        }
    }
}

// MARK: 存盘

/// 快照头里的元信息
struct FileSnapshotMeta {
    var lastEventId: UInt64 = 0
    var fingerprint: UInt64 = 0
    var uuid = ""
    var osBuild = ""
}

extension FileStore {
    static let magic: [UInt8] = Array("SOUFIDX1".utf8)

    /// 写临时文件再改名。只存原文和数值列，小写副本、位图、哈希表加载时重算。
    func save(to path: String, meta: FileSnapshotMeta) throws {
        let tmp = path + ".tmp"
        FileManager.default.createFile(atPath: tmp, contents: nil)
        guard let fh = FileHandle(forWritingAtPath: tmp) else { throw CocoaError(.fileWriteUnknown) }
        defer { try? fh.close() }
        var head = Data(Self.magic)
        func put<T: FixedWidthInteger>(_ v: T) { var x = v.littleEndian; withUnsafeBytes(of: &x) { head.append(contentsOf: $0) } }
        func putStr(_ s: String) { let b = Array(s.utf8); put(UInt32(b.count)); head.append(contentsOf: b) }
        put(UInt64(count)); put(UInt64(names.count)); put(meta.lastEventId); put(meta.fingerprint)
        putStr(meta.uuid); putStr(meta.osBuild)
        try fh.write(contentsOf: head)
        func dump<T>(_ a: [T]) throws {
            try a.withUnsafeBytes { raw in
                guard let base = raw.baseAddress, raw.count > 0 else { return }
                try fh.write(contentsOf: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: base), count: raw.count, deallocator: .none))
            }
        }
        try dump(nameOff); try dump(names); try dump(parent); try dump(mtime); try dump(size); try dump(flags)
        try fh.synchronize()
        try fh.close()
        if rename(tmp, path) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    static func load(from path: String) throws -> (FileStore, FileSnapshotMeta) {
        let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped)
        var pos = 0
        func need(_ n: Int) throws { if pos + n > data.count { throw CocoaError(.fileReadCorruptFile) } }
        func get<T: FixedWidthInteger>(_: T.Type) throws -> T {
            try need(MemoryLayout<T>.size)
            var v: T = 0
            _ = withUnsafeMutableBytes(of: &v) { data.copyBytes(to: $0, from: pos..<(pos + MemoryLayout<T>.size)) }
            pos += MemoryLayout<T>.size
            return T(littleEndian: v)
        }
        func getStr() throws -> String {
            let n = Int(try get(UInt32.self)); try need(n)
            let s = String(decoding: data[pos..<(pos + n)], as: UTF8.self); pos += n; return s
        }
        try need(magic.count)
        guard Array(data[0..<magic.count]) == magic else { throw CocoaError(.fileReadCorruptFile) }
        pos = magic.count
        let n = Int(try get(UInt64.self)), nameLen = Int(try get(UInt64.self))
        var meta = FileSnapshotMeta()
        meta.lastEventId = try get(UInt64.self); meta.fingerprint = try get(UInt64.self)
        meta.uuid = try getStr(); meta.osBuild = try getStr()
        func arr<T>(_ cnt: Int, _: T.Type) throws -> [T] {
            let bytes = cnt * MemoryLayout<T>.stride
            try need(bytes)
            let a = [T](unsafeUninitializedCapacity: cnt) { buf, inited in
                _ = data.copyBytes(to: UnsafeMutableRawBufferPointer(buf), from: pos..<(pos + bytes))
                inited = cnt
            }
            pos += bytes
            return a
        }
        let s = FileStore()
        s.nameOff = try arr(n + 1, UInt32.self)
        s.names = try arr(nameLen, UInt8.self)
        s.parent = try arr(n, UInt32.self)
        s.mtime = try arr(n, UInt32.self)
        s.size = try arr(n, UInt32.self)
        s.flags = try arr(n, UInt8.self)
        // 校验：偏移单调、parent < 下标
        guard s.nameOff.last.map({ Int($0) == nameLen }) ?? false else { throw CocoaError(.fileReadCorruptFile) }
        for i in 0..<n {
            if s.nameOff[i] > s.nameOff[i + 1] { throw CocoaError(.fileReadCorruptFile) }
            let p = s.parent[i]
            if p != none && Int(p) >= i { throw CocoaError(.fileReadCorruptFile) }
            if s.flags[i] & FileFlag.deleted != 0 { s.deletedCount += 1 }
            if s.flags[i] & FileFlag.root != 0 { s.roots.append(UInt32(i)) }
        }
        // 重算小写副本和位图
        s.folded = s.names.map { ($0 >= 65 && $0 <= 90) ? $0 + 32 : $0 }
        var bags = [UInt64](repeating: 0, count: n)
        s.folded.withUnsafeBufferPointer { fb in
            for i in 0..<n {
                let a = Int(s.nameOff[i]), b = Int(s.nameOff[i + 1]) - 1
                bags[i] = sou_bag(fb.baseAddress! + a, max(0, b - a))
            }
        }
        s.bag = bags
        s.rebuildTable()
        return (s, meta)
    }
}
