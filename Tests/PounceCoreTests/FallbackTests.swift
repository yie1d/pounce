import Foundation
import Testing
@testable import PounceCore

/// 没搜到时底下那几项：名字 + 命令
@Suite struct FallbackTests {
    @Test func oldKeysStillRead() throws {
        var c = Config()
        c.apply(try JSONC.parse(#"{ "fallbacks": ["files", "entries", "bd", { "name": "GitHub 搜", "run": "gh {q}" }] }"#))
        #expect(c.fallbacks.map(\.run) == ["fd {q}", "j {q}", "bd {q}", "gh {q}"])
        #expect(c.fallbacks[2].name == "百度搜")
        #expect(c.fallbacks[3].name == "GitHub 搜")
    }

    @Test func commandFillsQuery() {
        #expect(Fallback(name: "x", run: "fd {q}").command("abc") == "fd abc")
        #expect(Fallback(name: "x", run: "j work").command("abc") == "j work abc", "没写 {q} 就接在后面")
    }

    @Test func webOpensDirectlyOthersRoute() {
        let e = Engine(config: Config(), learner: Learner(file: nil))
        let items = e.fallbacks(for: QueryParser.parse("pounce", config: e.config))
        #expect(items.count == 3)
        #expect(items[0].title == "搜文件「pounce」")
        if case .route(_, let q) = items[0].payload { #expect(q == "fd pounce") } else { Issue.record("搜文件应该填进输入框") }
        if case .url(let u) = items[2].payload { #expect(u.contains("baidu.com") && u.contains("pounce")) } else { Issue.record("网页搜索应该直接打开") }
    }
}
