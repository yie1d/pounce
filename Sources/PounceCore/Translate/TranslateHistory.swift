import Foundation

/// 一条翻译记录
public struct TranslateRecord: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let source: String
    public let result: String
    public let sourceLanguage: TranslateLanguage?
    public let target: TranslateLanguage
    public let provider: String
    public let createdAt: Date

    public init(id: UUID = UUID(), source: String, result: String, sourceLanguage: TranslateLanguage?,
                target: TranslateLanguage, provider: String, createdAt: Date = Date()) {
        self.id = id; self.source = source; self.result = result; self.sourceLanguage = sourceLanguage
        self.target = target; self.provider = provider; self.createdAt = createdAt
    }
}

/// 翻译记录，最新的在前，最多 200 条。存 Paths.dataDir/translations.json，权限 600。
public final class TranslateHistory: @unchecked Sendable {
    public static let limit = 200

    private let file: String
    private let limit: Int
    private let lock = NSLock()
    private var records: [TranslateRecord]

    public init(file: String = Paths.dataDir + "/translations.json", limit: Int = TranslateHistory.limit) {
        self.file = file
        self.limit = max(1, limit)
        records = Self.load(file)
    }

    public var all: [TranslateRecord] { lock.withLock { records } }
    public var latest: TranslateRecord? { lock.withLock { records.first } }

    /// 加一条；同一原文 + 目标语言只留最新的
    public func add(_ r: TranslateRecord) throws {
        try mutate { rs in
            rs.removeAll { $0.source == r.source && $0.target == r.target }
            rs.insert(r, at: 0)
            if rs.count > limit { rs.removeLast(rs.count - limit) }
        }
    }

    public func clear() throws { try mutate { $0.removeAll() } }

    private func mutate(_ change: (inout [TranslateRecord]) -> Void) throws {
        try lock.withLock {
            var next = records
            change(&next)
            try Self.write(next, to: file)
            records = next
        }
    }

    static func load(_ file: String) -> [TranslateRecord] {
        guard let data = FileManager.default.contents(atPath: file) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return (try? d.decode([TranslateRecord].self, from: data)) ?? []
    }

    static func write(_ rs: [TranslateRecord], to file: String) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        let data = try e.encode(rs)
        let fm = FileManager.default
        Paths.ensure((file as NSString).deletingLastPathComponent)
        let tmp = file + ".tmp"
        guard fm.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp])
        }
        if fm.fileExists(atPath: file) {
            _ = try fm.replaceItemAt(URL(fileURLWithPath: file), withItemAt: URL(fileURLWithPath: tmp))
        } else {
            try fm.moveItem(atPath: tmp, toPath: file)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
    }
}
