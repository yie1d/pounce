import Foundation
import SQLite3

public struct ClipboardStoreError: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

/// 剪贴板历史库（SQLite）。所有读写在一个串行队列里。照 CVAssistant HistoryStore，去掉收藏 / 置顶。
public final class ClipboardStore: @unchecked Sendable {
    public enum AddResult: Equatable, Sendable {
        case added(String)      // 新加一条，带 id
        case promoted(String)   // 和更早的一条一样：挪到最上面
        case duplicate          // 和最新一条一样：跳过
    }

    public let path: String
    public let imagesDir: String
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "pounce.clipboard.store")

    /// path：库文件；imagesDir：图片目录（删图片只删这里面的）
    public init(path: String, imagesDir: String) throws {
        self.path = path
        self.imagesDir = (imagesDir as NSString).standardizingPath
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var c: OpaquePointer?
        let r = sqlite3_open_v2(path, &c, SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard r == SQLITE_OK else {
            let m = c.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(c)
            throw ClipboardStoreError(message: "打开剪贴板库失败：\(m)")
        }
        db = c
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path)
        try migrate()
    }

    /// 默认位置：数据目录/clipboard.sqlite，图片在 数据目录/clipboard/images/
    public static func openDefault() throws -> ClipboardStore {
        try ClipboardStore(path: Paths.dataDir + "/clipboard.sqlite", imagesDir: Paths.dataDir + "/clipboard/images")
    }

    deinit { sqlite3_close(db) }

    private func migrate() throws {
        try exec("""
        CREATE TABLE IF NOT EXISTS clips (
          id TEXT PRIMARY KEY,
          type TEXT NOT NULL,
          preview TEXT NOT NULL,
          full_text TEXT NOT NULL,
          paths TEXT,
          image_path TEXT,
          thumb_path TEXT,
          width INTEGER NOT NULL DEFAULT 0,
          height INTEGER NOT NULL DEFAULT 0,
          app_name TEXT,
          app_bundle TEXT,
          hash TEXT NOT NULL,
          created_at REAL NOT NULL
        )
        """, [])
        try exec("CREATE INDEX IF NOT EXISTS idx_clips_created ON clips(created_at DESC)", [])
        try exec("CREATE INDEX IF NOT EXISTS idx_clips_hash ON clips(hash)", [])
    }

    // MARK: 写

    /// 加一条。和最新一条一样就跳过；和更早的一样就把那条挪到最上面、更新时间和来源。之后按 maxItems 删最旧的。
    public func add(_ item: ClipItem, maxItems: Int) throws -> AddResult {
        try queue.sync {
            let latest = try fetch("\(Self.select) ORDER BY created_at DESC, rowid DESC LIMIT 1", []).first
            if latest?.hash == item.hash { return .duplicate }
            let now = Self.nextTime(after: latest?.createdAt)
            if let old = try fetch("\(Self.select) WHERE hash = ? LIMIT 1", [item.hash]).first {
                try exec("UPDATE clips SET created_at = ?, app_name = ?, app_bundle = ? WHERE id = ?",
                         [now.timeIntervalSince1970, item.appName, item.appBundleID, old.id])
                try trim(maxItems)
                return .promoted(old.id)
            }
            var it = item
            it.createdAt = now
            try insert(it)
            try trim(maxItems)
            return .added(it.id)
        }
    }

    /// 挪到最上面（粘贴 / 复制历史项后用）
    @discardableResult
    public func promote(id: String) -> Bool {
        queue.sync {
            let latest = try? fetch("\(Self.select) ORDER BY created_at DESC, rowid DESC LIMIT 1", []).first
            if latest?.id == id { return true }
            let now = Self.nextTime(after: latest?.createdAt)
            return (try? exec("UPDATE clips SET created_at = ? WHERE id = ?", [now.timeIntervalSince1970, id])) != nil
        }
    }

    /// 删一条。keepResources：留着图片文件（为了撤销）
    @discardableResult
    public func delete(id: String, keepResources: Bool) throws -> ClipItem? {
        try queue.sync {
            guard let it = try fetch("\(Self.select) WHERE id = ?", [id]).first else { return nil }
            try exec("DELETE FROM clips WHERE id = ?", [id])
            if !keepResources { purgeLocked(it) }
            return it
        }
    }

    /// 撤销删除：原样放回
    public func restore(_ it: ClipItem) throws {
        try queue.sync {
            try exec("DELETE FROM clips WHERE id = ?", [it.id])
            try insert(it)
        }
    }

    /// 删掉不再被任何一条引用的图片文件
    public func purgeResources(_ it: ClipItem) {
        queue.sync { purgeLocked(it) }
    }

    public func clearAll() throws {
        try queue.sync {
            try exec("DELETE FROM clips", [])
            let fm = FileManager.default
            for f in (try? fm.contentsOfDirectory(atPath: imagesDir)) ?? [] {
                try? fm.removeItem(atPath: imagesDir + "/" + f)
            }
        }
    }

    // MARK: 读

    public func count() -> Int {
        queue.sync {
            var st: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM clips", -1, &st, nil) == SQLITE_OK else { return 0 }
            defer { sqlite3_finalize(st) }
            return sqlite3_step(st) == SQLITE_ROW ? Int(sqlite3_column_int64(st, 0)) : 0
        }
    }

    public func item(id: String) -> ClipItem? {
        queue.sync { try? fetch("\(Self.select) WHERE id = ?", [id]).first }
    }

    /// 最近的在前。terms：每个词都要在正文、链接、来源 app 里出现（LIKE，ASCII 不分大小写）；types 为空表示不限类型。
    public func query(terms: [String] = [], types: [ClipType] = [], limit: Int = 500) throws -> [ClipItem] {
        try queue.sync {
            var conds: [String] = []
            var vals: [Any?] = []
            for t in terms where !t.isEmpty {
                conds.append("(preview LIKE ? ESCAPE '\\' OR full_text LIKE ? ESCAPE '\\' OR app_name LIKE ? ESCAPE '\\')")
                let p = "%" + Self.escapeLike(t) + "%"
                vals += [p, p, p]
            }
            if !types.isEmpty {
                conds.append("type IN (" + types.map { _ in "?" }.joined(separator: ",") + ")")
                vals += types.map { $0.rawValue }
            }
            let whereSQL = conds.isEmpty ? "" : " WHERE " + conds.joined(separator: " AND ")
            return try fetch("\(Self.select)\(whereSQL) ORDER BY created_at DESC, rowid DESC LIMIT ?", vals + [limit])
        }
    }

    // MARK: 内部（都在 queue 里调用）

    /// 新时间至少比最新一条晚 1 ms，保证顺序
    static func nextTime(after latest: Date?) -> Date {
        let now = Date()
        guard let latest, now <= latest else { return now }
        return latest.addingTimeInterval(0.001)
    }

    static func escapeLike(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
    }

    private func insert(_ it: ClipItem) throws {
        try exec("""
        INSERT INTO clips (id, type, preview, full_text, paths, image_path, thumb_path, width, height,
                           app_name, app_bundle, hash, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """, [it.id, it.type.rawValue, it.preview, it.fullText, it.paths.isEmpty ? nil : it.paths.joined(separator: "\n"),
              it.imagePath, it.thumbPath, it.width, it.height, it.appName, it.appBundleID, it.hash,
              it.createdAt.timeIntervalSince1970])
    }

    private func trim(_ maxItems: Int) throws {
        let n = max(1, maxItems)
        let old = try fetch("\(Self.select) ORDER BY created_at DESC, rowid DESC LIMIT -1 OFFSET ?", [n])
        guard !old.isEmpty else { return }
        for it in old { try exec("DELETE FROM clips WHERE id = ?", [it.id]) }
        for it in old { purgeLocked(it) }
    }

    private func purgeLocked(_ it: ClipItem) {
        for p in [it.imagePath, it.thumbPath].compactMap({ $0 }) {
            let sp = (p as NSString).standardizingPath
            guard sp.hasPrefix(imagesDir + "/") else { continue }   // 只删自己目录里的
            let used = (try? fetch("\(Self.select) WHERE image_path = ? OR thumb_path = ? LIMIT 1", [p, p]))?.isEmpty == false
            if !used { try? FileManager.default.removeItem(atPath: sp) }
        }
    }

    private static let select = """
    SELECT id, type, preview, full_text, paths, image_path, thumb_path, width, height,
           app_name, app_bundle, hash, created_at FROM clips
    """

    private func fetch(_ sql: String, _ vals: [Any?]) throws -> [ClipItem] {
        let st = try prepare(sql, vals)
        defer { sqlite3_finalize(st) }
        var out: [ClipItem] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let paths = col(st, 4).map { $0.split(separator: "\n").map(String.init) } ?? []
            out.append(ClipItem(id: col(st, 0) ?? UUID().uuidString, type: ClipType(rawValue: col(st, 1) ?? "") ?? .text,
                                preview: col(st, 2) ?? "", fullText: col(st, 3) ?? "", paths: paths,
                                imagePath: col(st, 5), thumbPath: col(st, 6),
                                width: Int(sqlite3_column_int64(st, 7)), height: Int(sqlite3_column_int64(st, 8)),
                                appName: col(st, 9), appBundleID: col(st, 10),
                                hash: col(st, 11) ?? "", createdAt: Date(timeIntervalSince1970: sqlite3_column_double(st, 12))))
        }
        return out
    }

    private func exec(_ sql: String, _ vals: [Any?]) throws {
        let st = try prepare(sql, vals)
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_DONE else { throw ClipboardStoreError(message: "执行失败：\(errmsg)") }
    }

    private func prepare(_ sql: String, _ vals: [Any?]) throws -> OpaquePointer? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            throw ClipboardStoreError(message: "语句准备失败：\(errmsg)")
        }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, v) in vals.enumerated() {
            let pos = Int32(i + 1)
            switch v {
            case nil: sqlite3_bind_null(st, pos)
            case let s as String: sqlite3_bind_text(st, pos, s, -1, transient)
            case let n as Int: sqlite3_bind_int64(st, pos, Int64(n))
            case let d as Double: sqlite3_bind_double(st, pos, d)
            default:
                sqlite3_finalize(st)
                throw ClipboardStoreError(message: "不支持的参数类型（第 \(pos) 个）")
            }
        }
        return st
    }

    private var errmsg: String { db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown" }

    private func col(_ st: OpaquePointer?, _ i: Int32) -> String? {
        sqlite3_column_text(st, i).map { String(cString: $0) }
    }
}
