import Foundation

public struct JSONCError: Error, CustomStringConvertible {
    public let message: String
    public var description: String { message }
}

/// 读带注释的 JSON：去掉 // 和 /* */ 注释，以及 } ] 前多余的逗号。字符串里的内容原样保留。
/// 去掉的字节换成空格（换行保留），长度和原文完全一样：报错行号、写回时的插入位置都和原文件对得上。
public enum JSONC {
    public static func strip(_ text: String) throws -> String {
        String(decoding: try stripBytes(Array(text.utf8)), as: UTF8.self)
    }

    static func stripBytes(_ s: [UInt8]) throws -> [UInt8] {
        var out = s
        let n = s.count
        var i = 0
        func starts(_ a: UInt8, _ b: UInt8, at j: Int) -> Bool { j + 1 < n && s[j] == a && s[j + 1] == b }
        let slash = UInt8(ascii: "/"), star = UInt8(ascii: "*"), quote = UInt8(ascii: "\""), bs = UInt8(ascii: "\\")
        let nl = UInt8(ascii: "\n"), comma = UInt8(ascii: ","), space = UInt8(ascii: " ")
        func blank(_ a: Int, _ b: Int) { for k in a..<min(b, n) where out[k] != nl { out[k] = space } }
        while i < n {
            let c = s[i]
            if c == quote {
                var j = i + 1
                while j < n && s[j] != quote { j += (s[j] == bs) ? 2 : 1 }
                i = j + 1
            } else if starts(slash, slash, at: i) {
                let st = i
                while i < n && s[i] != nl { i += 1 }
                blank(st, i)
            } else if starts(slash, star, at: i) {
                var j = i + 2
                while j < n && !starts(star, slash, at: j) { j += 1 }
                if j >= n { throw JSONCError(message: "有一个 /* 注释没有用 */ 结束") }
                blank(i, j + 2)
                i = j + 2
            } else if c == comma {
                var j = i + 1
                while j < n {
                    if s[j] == 0x20 || s[j] == 0x09 || s[j] == 0x0A || s[j] == 0x0D { j += 1 }
                    else if starts(slash, slash, at: j) { while j < n && s[j] != nl { j += 1 } }
                    else if starts(slash, star, at: j) {
                        var k = j + 2
                        while k < n && !starts(star, slash, at: k) { k += 1 }
                        j = min(k + 2, n)
                    } else { break }
                }
                if j < n && (s[j] == UInt8(ascii: "}") || s[j] == UInt8(ascii: "]")) { out[i] = space }
                i += 1
            } else {
                i += 1
            }
        }
        return out
    }

    /// 解析成有序字典（保留键的顺序）。同一层重复的键报错。
    public static func parse(_ text: String) throws -> JSONValue {
        let stripped = try strip(text)
        var p = JSONParser(Array(stripped.utf8))
        let v = try p.parseValue()
        p.skipWS()
        if p.i < p.s.count { throw p.error("最外层后面多了内容") }
        return v
    }

    /// 解析并返回每个对象在原文里的位置。
    public static func parseWithSpans(_ text: String) throws -> (JSONValue, [[String]: ObjectSpan]) {
        let bytes = try stripBytes(Array(text.utf8))
        var p = JSONParser(bytes)
        let v = try p.parseValue()
        p.skipWS()
        if p.i < p.s.count { throw p.error("最外层后面多了内容") }
        return (v, p.spans)
    }

    public static func load(_ path: String) throws -> JSONValue {
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return try parse(text)
    }
}

/// 保留键顺序的 JSON 值。
public indirect enum JSONValue: Sendable, Equatable {
    case object([(String, JSONValue)])
    case array([JSONValue])
    case string(String)
    case number(Double)
    case bool(Bool)
    case null

    public static func == (a: JSONValue, b: JSONValue) -> Bool {
        switch (a, b) {
        case (.object(let x), .object(let y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
        case (.array(let x), .array(let y)): return x == y
        case (.string(let x), .string(let y)): return x == y
        case (.number(let x), .number(let y)): return x == y
        case (.bool(let x), .bool(let y)): return x == y
        case (.null, .null): return true
        default: return false
        }
    }

    public subscript(key: String) -> JSONValue? {
        if case .object(let pairs) = self { return pairs.first { $0.0 == key }?.1 }
        return nil
    }
    public var string: String? {
        switch self {
        case .string(let s): return s
        case .number(let d): return d == d.rounded() ? String(Int(d)) : String(d)
        default: return nil
        }
    }
    public var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    public var int: Int? { if case .number(let d) = self { return Int(d) }; return nil }
    public var double: Double? { if case .number(let d) = self { return d }; return nil }
    public var array: [JSONValue]? { if case .array(let a) = self { return a }; return nil }
    public var pairs: [(String, JSONValue)]? { if case .object(let p) = self { return p }; return nil }
    public var stringArray: [String]? { array?.compactMap { $0.string } }
}

/// 对象在原文里的位置，写回文件时用（strip 保持长度不变，所以偏移就是原文偏移）。
public struct ObjectSpan: Sendable {
    public var open: Int                 // { 的位置
    public var close: Int                // } 的位置
    public var members: [(key: String, keyStart: Int, valueStart: Int, valueEnd: Int)]
}

struct JSONParser {
    let s: [UInt8]
    var i = 0
    var path: [String] = []
    var spans: [[String]: ObjectSpan] = [:]
    init(_ s: [UInt8]) { self.s = s }

    func error(_ msg: String) -> JSONCError {
        let line = s[0..<min(i, s.count)].filter { $0 == 0x0A }.count + 1
        return JSONCError(message: "第 \(line) 行：\(msg)")
    }
    mutating func skipWS() { while i < s.count, [0x20, 0x09, 0x0A, 0x0D].contains(s[i]) { i += 1 } }

    mutating func parseValue() throws -> JSONValue {
        skipWS()
        guard i < s.count else { throw error("内容不完整") }
        switch s[i] {
        case UInt8(ascii: "{"): return try parseObject()
        case UInt8(ascii: "["): return try parseArray()
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"): try expect("true"); return .bool(true)
        case UInt8(ascii: "f"): try expect("false"); return .bool(false)
        case UInt8(ascii: "n"): try expect("null"); return .null
        default: return try parseNumber()
        }
    }
    mutating func expect(_ word: String) throws {
        let w = Array(word.utf8)
        guard i + w.count <= s.count, Array(s[i..<i + w.count]) == w else { throw error("看不懂这里的值") }
        i += w.count
    }
    mutating func parseObject() throws -> JSONValue {
        let open = i
        i += 1
        var pairs: [(String, JSONValue)] = []
        var members: [(key: String, keyStart: Int, valueStart: Int, valueEnd: Int)] = []
        var seen = Set<String>()
        skipWS()
        if i < s.count, s[i] == UInt8(ascii: "}") {
            spans[path] = ObjectSpan(open: open, close: i, members: [])
            i += 1; return .object(pairs)
        }
        while true {
            skipWS()
            guard i < s.count, s[i] == UInt8(ascii: "\"") else { throw error("这里应该是一个用双引号括起来的名字") }
            let keyStart = i
            let key = try parseString()
            if seen.contains(key) { throw error("同一层里有两个「\(key)」") }
            seen.insert(key)
            skipWS()
            guard i < s.count, s[i] == UInt8(ascii: ":") else { throw error("「\(key)」后面少了冒号") }
            i += 1
            skipWS()
            let valueStart = i
            path.append(key)
            let v = try parseValue()
            path.removeLast()
            members.append((key: key, keyStart: keyStart, valueStart: valueStart, valueEnd: i))
            pairs.append((key, v))
            skipWS()
            guard i < s.count else { throw error("少了 }") }
            if s[i] == UInt8(ascii: ",") { i += 1; skipWS(); if i < s.count, s[i] == UInt8(ascii: "}") { spans[path] = ObjectSpan(open: open, close: i, members: members); i += 1; return .object(pairs) }; continue }
            if s[i] == UInt8(ascii: "}") { spans[path] = ObjectSpan(open: open, close: i, members: members); i += 1; return .object(pairs) }
            throw error("「\(key)」这一项后面少了逗号")
        }
    }
    mutating func parseArray() throws -> JSONValue {
        i += 1
        var arr: [JSONValue] = []
        skipWS()
        if i < s.count, s[i] == UInt8(ascii: "]") { i += 1; return .array(arr) }
        while true {
            arr.append(try parseValue())
            skipWS()
            guard i < s.count else { throw error("少了 ]") }
            if s[i] == UInt8(ascii: ",") { i += 1; continue }
            if s[i] == UInt8(ascii: "]") { i += 1; return .array(arr) }
            throw error("列表里少了逗号")
        }
    }
    mutating func parseString() throws -> String {
        i += 1
        var bytes = [UInt8]()
        while i < s.count {
            let c = s[i]
            if c == UInt8(ascii: "\"") { i += 1; return String(decoding: bytes, as: UTF8.self) }
            if c == UInt8(ascii: "\\") {
                i += 1
                guard i < s.count else { break }
                let e = s[i]
                switch e {
                case UInt8(ascii: "n"): bytes.append(0x0A)
                case UInt8(ascii: "t"): bytes.append(0x09)
                case UInt8(ascii: "r"): bytes.append(0x0D)
                case UInt8(ascii: "b"): bytes.append(0x08)
                case UInt8(ascii: "f"): bytes.append(0x0C)
                case UInt8(ascii: "u"):
                    guard i + 4 < s.count, let code = UInt32(String(decoding: s[i + 1...i + 4], as: UTF8.self), radix: 16) else {
                        throw error("\\u 后面要跟 4 位十六进制")
                    }
                    i += 4
                    var scalar = code
                    // 代理对
                    if (0xD800...0xDBFF).contains(code), i + 6 < s.count, s[i + 1] == UInt8(ascii: "\\"), s[i + 2] == UInt8(ascii: "u"),
                       let low = UInt32(String(decoding: s[i + 3...i + 6], as: UTF8.self), radix: 16) {
                        scalar = 0x10000 + ((code - 0xD800) << 10) + (low - 0xDC00)
                        i += 6
                    }
                    if let u = Unicode.Scalar(scalar) { bytes.append(contentsOf: Array(String(Character(u)).utf8)) }
                default: bytes.append(e)
                }
                i += 1
                continue
            }
            bytes.append(c)
            i += 1
        }
        throw error("字符串少了结尾的双引号")
    }
    mutating func parseNumber() throws -> JSONValue {
        let start = i
        while i < s.count, "+-0123456789.eE".utf8.contains(s[i]) { i += 1 }
        guard i > start, let d = Double(String(decoding: s[start..<i], as: UTF8.self)) else { throw error("看不懂这里的值") }
        return .number(d)
    }
}
