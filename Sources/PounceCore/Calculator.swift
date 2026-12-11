import Foundation

/// 计算器：直接打 3*1024、0xff、50% of 380、sqrt(2)。
/// 自己写的递归下降解析，不用 NSExpression（输错会抛 ObjC 异常，进程直接崩）。
public enum Calculator {
    /// 像算式才算：至少一个数字，并且有运算符、函数，或是 0x / 0b / 0o 写法。光一个数字不算（免得盖住 app 搜索）。
    public static func evaluate(_ input: String) -> Double? {
        let s = normalize(input)
        guard s.contains(where: { $0.isNumber }) else { return nil }
        let lower = s.lowercased()
        let hasOp = s.contains(where: { "+-*/%^()".contains($0) }) || lower.contains(" of ")
            || functions.keys.contains(where: { lower.contains($0 + "(") })
        let isRadix = lower.hasPrefix("0x") || lower.hasPrefix("0b") || lower.hasPrefix("0o")
        guard hasOp || isRadix else { return nil }
        // 只有一个负号的数字（-5）也不算
        if !isRadix, Double(s.trimmingCharacters(in: .whitespaces)) != nil { return nil }
        var p = Parser(Array(lower))
        guard let v = p.parseExpression(), p.atEnd, v.isFinite else { return nil }
        return v
    }

    /// 结果怎么显示：title 带千分位，copy 是复制用的纯数字，hex 是整数时的十六进制
    public static func format(_ v: Double) -> (title: String, copy: String, hex: String?) {
        if v == v.rounded(), abs(v) < 1e15 {
            let i = Int64(v)
            let f = NumberFormatter()
            f.numberStyle = .decimal
            f.usesGroupingSeparator = true
            f.locale = Locale(identifier: "en_US")
            let hex = i >= 0 ? "0x" + String(i, radix: 16, uppercase: true) : nil
            return (f.string(from: NSNumber(value: i)) ?? String(i), String(i), hex)
        }
        var t = String(format: "%.10g", v)
        if t.contains("e") == false, t.contains(".") {
            while t.hasSuffix("0") { t.removeLast() }
            if t.hasSuffix(".") { t.removeLast() }
        }
        return (t, t, nil)
    }

    /// 全角、中文符号换成半角
    static func normalize(_ s: String) -> String {
        var out = ""
        for c in s {
            switch c {
            case "×", "＊": out.append("*")
            case "÷", "／": out.append("/")
            case "（": out.append("(")
            case "）": out.append(")")
            case "＋": out.append("+")
            case "－", "—": out.append("-")
            case "％": out.append("%")
            case "，": out.append(",")
            case "。": out.append(".")
            default: out.append(c)
            }
        }
        return out
    }

    static let functions: [String: (Double) -> Double] = [
        "sqrt": { $0.squareRoot() }, "abs": { Swift.abs($0) }, "round": { $0.rounded() },
        "floor": { $0.rounded(.down) }, "ceil": { $0.rounded(.up) },
        "ln": { Foundation.log($0) }, "log": { Foundation.log10($0) }, "log2": { Foundation.log2($0) },
        "sin": { Foundation.sin($0) }, "cos": { Foundation.cos($0) }, "tan": { Foundation.tan($0) },
    ]

    /// expr   = term (('+'|'-') term)*
    /// term   = power (('*'|'/'|'%' mod) power)*  |  power '% of' power
    /// power  = unary ('^' power)?
    /// unary  = '-' unary | postfix
    /// postfix= primary '%'?     （后面不接数字时是百分号）
    struct Parser {
        let c: [Character]
        var i = 0
        init(_ c: [Character]) { self.c = c }

        var atEnd: Bool { mutating get { skip(); return i >= c.count } }

        mutating func skip() { while i < c.count, c[i] == " " { i += 1 } }
        mutating func peek() -> Character? { skip(); return i < c.count ? c[i] : nil }
        mutating func eat(_ s: String) -> Bool {
            skip()
            let a = Array(s)
            guard i + a.count <= c.count, Array(c[i..<(i + a.count)]) == a else { return false }
            i += a.count
            return true
        }

        mutating func parseExpression() -> Double? {
            guard var v = parseTerm() else { return nil }
            while true {
                if eat("+") { guard let r = parseTerm() else { return nil }; v += r }
                else if eat("-") { guard let r = parseTerm() else { return nil }; v -= r }
                else { return v }
            }
        }

        mutating func parseTerm() -> Double? {
            guard var v = parsePower() else { return nil }
            while true {
                if eat("**") { guard let r = parsePower() else { return nil }; v = Foundation.pow(v, r) }
                else if eat("*") { guard let r = parsePower() else { return nil }; v *= r }
                else if eat("/") { guard let r = parsePower(), r != 0 else { return nil }; v /= r }
                else if eat("of") { guard let r = parsePower() else { return nil }; v *= r }   // 50% of 380
                else if peek() == "%" , isModAhead() { i += 1; guard let r = parsePower(), r != 0 else { return nil }; v = v.truncatingRemainder(dividingBy: r) }
                else { return v }
            }
        }

        /// % 后面跟着数字、括号、函数名：取余；否则是百分号
        mutating func isModAhead() -> Bool {
            var j = i + 1
            while j < c.count, c[j] == " " { j += 1 }
            guard j < c.count else { return false }
            if c[j] == "o", j + 1 < c.count, c[j + 1] == "f" { return false }
            return c[j].isNumber || c[j] == "(" || c[j] == "." || c[j].isLetter
        }

        mutating func parsePower() -> Double? {
            guard let b = parseUnary() else { return nil }
            if eat("^") { guard let e = parsePower() else { return nil }; return Foundation.pow(b, e) }
            return b
        }

        mutating func parseUnary() -> Double? {
            if eat("-") { return parseUnary().map { -$0 } }
            if eat("+") { return parseUnary() }
            return parsePostfix()
        }

        mutating func parsePostfix() -> Double? {
            guard var v = parsePrimary() else { return nil }
            if peek() == "%", !isModAhead() { i += 1; v /= 100 }
            return v
        }

        mutating func parsePrimary() -> Double? {
            skip()
            guard i < c.count else { return nil }
            if eat("(") {
                guard let v = parseExpression(), eat(")") else { return nil }
                return v
            }
            // 函数、常量
            if c[i].isLetter {
                var j = i
                while j < c.count, c[j].isLetter || c[j].isNumber { j += 1 }
                let name = String(c[i..<j])
                if name == "pi" { i = j; return Double.pi }
                if name == "e" { i = j; return M_E }
                if let f = Calculator.functions[name] {
                    i = j
                    guard eat("("), let v = parseExpression(), eat(")") else { return nil }
                    return f(v)
                }
                return nil
            }
            return parseNumber()
        }

        mutating func parseNumber() -> Double? {
            skip()
            if i + 1 < c.count, c[i] == "0", let radix = ["x": 16, "b": 2, "o": 8][String(c[i + 1])] {
                var j = i + 2
                var digits = ""
                while j < c.count, c[j].isHexDigit || c[j] == "_" { if c[j] != "_" { digits.append(c[j]) }; j += 1 }
                guard !digits.isEmpty, let v = Int64(digits, radix: radix) else { return nil }
                i = j
                return Double(v)
            }
            var j = i
            var s = ""
            while j < c.count, c[j].isNumber || c[j] == "." || c[j] == "_" || c[j] == "," {
                if c[j] != "_" && c[j] != "," { s.append(c[j]) }
                j += 1
            }
            // 科学计数 1e3
            if j < c.count, c[j] == "e", j + 1 < c.count, c[j + 1].isNumber || c[j + 1] == "-" || c[j + 1] == "+" {
                var k = j + 1
                var e = "e"
                if c[k] == "-" || c[k] == "+" { e.append(c[k]); k += 1 }
                var any = false
                while k < c.count, c[k].isNumber { e.append(c[k]); k += 1; any = true }
                if any { s += e; j = k }
            }
            guard !s.isEmpty, let v = Double(s) else { return nil }
            i = j
            return v
        }
    }
}

/// 直接打算式：结果排第一，↩ 复制。
public final class CalcProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.apps]
    private var enabled = true
    private let lock = NSLock()
    public init() {}
    public func reload(config: Config) { lock.lock(); enabled = config.isEnabled("calc"); lock.unlock() }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        lock.lock(); let on = enabled; lock.unlock()
        guard on, let v = Calculator.evaluate(q.text) else { return [] }
        let f = Calculator.format(v)
        // 十六进制只在算式里用了 0x / 0b / 0o 并且有运算时才带上
        let expr = q.text.trimmingCharacters(in: .whitespaces)
        let lower = expr.lowercased()
        let radix = lower.contains("0x") || lower.contains("0b") || lower.contains("0o")
        let showHex = radix && expr.contains(where: { "+-*/%^()".contains($0) })
        let sub = [expr, showHex ? f.hex : nil].compactMap { $0 }.joined(separator: "  ·  ")
        return [Item(id: "calc", kind: .calc, title: "= " + f.title, subtitle: sub, icon: .symbol("equal.square"),
                     payload: .calc(f.copy), score: Ranker.exactBase * 8, latched: true)]
    }
}
