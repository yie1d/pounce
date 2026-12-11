import Foundation
import Testing
@testable import PounceCore

/// 设置页编辑小窗的检查规则、app 写法
@Suite struct SettingsRulesTests {
    let others = [WebEngine(prefix: "bd", name: "百度", template: "https://www.baidu.com/s?wd={query}")]

    func problem(_ prefix: String, _ name: String, _ url: String) -> String? {
        WebEngine(prefix: prefix, name: name, template: url).problem(others: others)
    }

    @Test func testWebEngineOK() {
        #expect(problem("gh", "GitHub", "https://github.com/search?q={query}") == nil)
        #expect(problem("dict", "词典", "dict://{query}") == nil)   // 非 http 的 scheme 也行
    }

    @Test func testWebEngineProblems() {
        #expect(problem("gh", "GitHub", "https://github.com/search?q=") == "网址里要有 {query}，代表要搜的字")
        #expect(problem("gh", "GitHub", "") == "网址不能为空")
        #expect(problem("gh", "GitHub", "github.com/search?q={query}")?.hasPrefix("网址不对") == true)
        #expect(problem("gh", "GitHub", "https:///s?q={query}") == "网址里没有网站域名")
        #expect(problem("gh", " ", "https://github.com/search?q={query}") == "名字不能为空")
        #expect(problem("", "GitHub", "https://github.com/search?q={query}") == "关键词不能为空")
        #expect(problem("g h", "GitHub", "https://github.com/search?q={query}") == "关键词不能有空格")
        #expect(problem("bd", "又一个", "https://x.com/?q={query}") == "关键词「bd」已经给「百度」用了")
    }

    @Test func testAppRef() {
        #expect(AppRef.displayName("/Applications/iTerm.app") == "iTerm")
        #expect(AppRef.displayName("~/Applications/Sublime Text.app") == "Sublime Text")
        #expect(AppRef.displayName("iTerm") == "iTerm")   // 旧写法
        #expect(AppRef.isBundleID("com.googlecode.iterm2"))
        #expect(!AppRef.isBundleID("Sublime Text"))
        #expect(!AppRef.isBundleID("/Applications/iTerm.app"))
        #expect(!AppRef.isBundleID("Foo.app"))
    }

    @Test func testOpenWithMenuForFilesAndFolders() {
        let c = Config()
        let file = Item(id: "f", kind: .file, title: "a.txt", payload: .path("/tmp/a.txt"))
        let folder = Item(id: "d", kind: .folder, title: "tmp", payload: .path("/tmp"))
        for it in [file, folder] {
            let all = Actions.all(for: it, config: c)
            // 只有一项「打开方式…」，不再有写死的「用 xx 打开」
            #expect(all.filter { $0.kind == .openWithMenu }.map(\.title) == ["打开方式…"])
            #expect(all.filter { $0.kind == .openWith }.isEmpty)
        }
        let app = Item(id: "a", kind: .app, title: "x", payload: .path("/Applications/Safari.app"))
        #expect(!Actions.all(for: app, config: c).contains { $0.kind == .openWithMenu })
    }
}
