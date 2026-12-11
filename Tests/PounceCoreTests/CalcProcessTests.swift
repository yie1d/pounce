import Foundation
import Testing
@testable import PounceCore

/// 计算器、port / kill 的解析。
@Suite struct CalcProcessTests {
    @Test func calcValues() {
        let cases: [(String, Double)] = [
            ("3*1024", 3072), ("0xff", 255), ("0b101+1", 6), ("50% of 380", 190), ("380*15%", 57),
            ("(1+2)×3", 9), ("10%3", 1), ("2^10", 1024), ("2**3", 8), ("1e3+1", 1001), ("-2*3", -6),
            ("1,024*2", 2048), ("（4+4）÷2", 4), ("sqrt(16)", 4), ("2*pi", 2 * Double.pi),
        ]
        for (s, v) in cases {
            let r = Calculator.evaluate(s)
            #expect(r != nil && abs(r! - v) < 1e-9, Comment(rawValue: s))
        }
    }

    @Test func notCalc() {
        // 光一个数字、app 名、算不出来的都不当算式
        for s in ["1420", "-5", "wx", "iTerm2", "1/0", "3*", "my-app", "sqrt", "e", "a+b"] {
            #expect(Calculator.evaluate(s) == nil, Comment(rawValue: s))
        }
    }

    @Test func calcFormat() {
        #expect(Calculator.format(3072).title == "3,072")
        #expect(Calculator.format(3072).copy == "3072")
        #expect(Calculator.format(1.5).copy == "1.5")
        #expect(Calculator.format(2.0 / 3).copy == "0.6666666667")
    }

    @Test func processQuery() {
        let c = Config()
        let p = QueryParser.parse("port 1420", config: c)
        #expect(p.mode == .process && p.sub == "port" && p.text == "1420")
        let k = QueryParser.parse("kill chrome", config: c)
        #expect(k.mode == .process && k.sub == "kill" && k.text == "chrome")
        #expect(QueryParser.parse("port", config: c).mode == .apps, "不带空格还是搜 app")
        var off = Config(); off.enabled["process"] = false
        #expect(QueryParser.parse("port 1420", config: off).mode == .apps)
    }

    @Test func calcProviderFirst() {
        let e = Engine(config: Config(), learner: Learner(file: nil))
        for p in CoreProviders.make() where !(p is FilesProvider) { e.register(p) }
        let r = e.search(QueryParser.parse("3*1024", config: Config()))
        #expect(r.first?.kind == .calc)
        #expect(r.first?.payload == .calc("3072"))
    }
}

/// 条目 _do: exec
@Suite struct EntriesExecTests {
    @Test func execEntry() throws {
        let f = NSTemporaryDirectory() + "pounce-entries-\(UUID().uuidString).jsonc"
        defer { try? FileManager.default.removeItem(atPath: f) }
        try #"{ "token": { "_v": "echo hi", "_do": "exec" } }"#.write(toFile: f, atomically: true, encoding: .utf8)
        let p = EntriesProvider(file: f)
        p.load(force: true)
        let r = p.search(QueryParser.parse("j token", config: Config()), limit: 10, cancel: CancelToken())
        let it = try #require(r.first { $0.title == "token" })
        #expect(it.payload == .entry(path: ["token"], value: "echo hi", action: .exec))
        #expect(Actions.title(.primary, for: it) == "后台执行")
        #expect(Actions.title(.iterm, for: it) == "在终端执行")
    }
}

/// 在文件夹里跑 >：~/x/ > cmd
@Suite struct ShellInDirTests {
    @Test func browsePathShell() throws {
        let dir = NSTemporaryDirectory() + "pounce shell \(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let c = Config()
        let q = QueryParser.parse(dir + "/ > git status", config: c)
        #expect(q.mode == .shell && q.text == "git status" && q.shellDir == dir)
        let p = ShellProvider()
        let it = try #require(p.search(q, limit: 5, cancel: CancelToken()).first)
        #expect(it.payload == .shell("cd '\(dir)' && git status"))
        let q0 = QueryParser.parse(dir + "/ >", config: c)
        #expect(p.search(q0, limit: 5, cancel: CancelToken()).first?.payload == .shell("cd '\(dir)'"))
        #expect(QueryParser.parse(dir + "/", config: c).mode == .browse, "没有 > 还是列文件夹")
        #expect(QueryParser.parse("/no/such/dir > ls", config: c).mode == .browse, "文件夹不存在不当命令")
        #expect(ShellProvider.quote("a'b") == "'a'\\''b'")
    }
}

/// 路径后面的 :类型
@Suite struct BrowseTypeTests {
    @Test func browseColon() throws {
        let dir = NSTemporaryDirectory() + "pounce-browse-\(UUID().uuidString)"
        try FileManager.default.createDirectory(atPath: dir + "/sub", withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: dir + "/a.png", contents: Data())
        FileManager.default.createFile(atPath: dir + "/b.txt", contents: Data())
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let c = Config()
        let p = BrowseProvider(); p.reload(config: c)
        let titles = { (s: String) in Set(p.search(QueryParser.parse(s, config: c), limit: 20, cancel: CancelToken()).map(\.title)) }
        #expect(titles(dir + "/ :dir") == ["sub"])
        #expect(titles(dir + "/ :img") == ["a.png"])
        #expect(titles(dir + "/") == ["sub", "a.png", "b.txt"])
        #expect(QueryParser.parse(dir + "/ :d", config: c).typeHint == ":d")
    }
}
