import Foundation
import Testing
@testable import PounceCore

@Suite struct ConfigWriterTests {
    func parse(_ text: String) throws -> Config {
        var c = Config()
        c.apply(try JSONC.parse(text))
        return c
    }

    let sample = """
    // 我的配置
    {
      "hotkey": "cmd+space", // 主热键
      /* 开头词 */
      "prefixes": { "files": "fd", "entries": "j" },
      "files": {
        "roots": ["~"],
        // 隐藏的也搜
        "hidden": true,
      },
      "aliases": {
        "kc": "app:/Applications/KiroCrew.app", // 常用
        "wx": "app:/Applications/WeChat.app"
      }
    }

    """

    @Test func testChangeValueKeepsComments() throws {
        var c = try parse(sample)
        c.hotkey = "alt+space"
        let out = try ConfigWriter.render(c, original: sample)
        #expect(out == sample.replacingOccurrences(of: "\"cmd+space\"", with: "\"alt+space\""))
        #expect(try parse(out).hotkey == "alt+space")
    }

    @Test func testUnchangedIsIdentical() throws {
        let c = try parse(sample)
        #expect(try ConfigWriter.render(c, original: sample) == sample)
    }

    @Test func testAddKeysAndNestedObject() throws {
        var c = try parse(sample)
        c.indexHidden = false           // 已有键
        c.useGitignore = true           // files 里新加
        c.shellPrefix = ";"             // 单行对象里新加
        c.panelWidth = 900              // 整个 appearance 对象新加
        c.enabled["clipboard"] = false  // 字典新加
        let out = try ConfigWriter.render(c, original: sample)
        let r = try parse(out)
        #expect(!(r.indexHidden))
        #expect(r.useGitignore)
        #expect(r.shellPrefix == ";")
        #expect(r.panelWidth == 900)
        #expect(!(r.isEnabled("clipboard")))
        #expect(r.visibleRows == 8)
        for comment in ["// 我的配置", "// 主热键", "/* 开头词 */", "// 隐藏的也搜", "// 常用"] {
            #expect(out.contains(comment))
        }
        #expect(out.contains("\"prefixes\": { \"files\": \"fd\", \"entries\": \"j\", \"shell\": \";\" }"))
        #expect(out.contains("\"appearance\": {\n    \"width\": 900\n  }"))
        // 只写和默认不同的：rows 没写进去
        #expect(!(out.contains("\"rows\"")))
        #expect(!(out.contains("\"dirs\"")))
    }

    @Test func testAddAfterLastMemberWithLineComment() throws {
        let text = "{\n  \"hotkey\": \"cmd+space\" // 主热键, 别改\n}\n"
        var c = try parse(text)
        c.filesPrefix = "f"
        let out = try ConfigWriter.render(c, original: text)
        #expect(out == "{\n  \"hotkey\": \"cmd+space\", // 主热键, 别改\n  \"prefixes\": {\n    \"files\": \"f\"\n  }\n}\n")
    }

    @Test func testAliasesAddAndRemove() throws {
        var c = try parse(sample)
        c.aliases["wx"] = nil
        c.aliases["dd"] = "app:/Applications/DingTalk.app"
        let out = try ConfigWriter.render(c, original: sample)
        let r = try parse(out)
        #expect(r.aliases == ["kc": "app:/Applications/KiroCrew.app", "dd": "app:/Applications/DingTalk.app"])
        #expect(out.contains("// 常用"))
        #expect(!(out.contains("WeChat")))

        // 全删光
        var c2 = try parse(sample)
        c2.aliases = [:]
        #expect(try parse(try ConfigWriter.render(c2, original: sample)).aliases == [:])
    }

    @Test func testEmptyObjects() throws {
        var c = Config()
        c.aliases["kc"] = "app:/x.app"
        let inline = "{ \"aliases\": {} }"
        #expect(try ConfigWriter.render(c, original: inline) == "{ \"aliases\": { \"kc\": \"app:/x.app\" } }")
        let multi = "{\n  \"aliases\": {\n  }\n}"
        let out = try ConfigWriter.render(c, original: multi)
        #expect(try parse(out).aliases == ["kc": "app:/x.app"])
        let top = try ConfigWriter.render(c, original: "// 空\n{\n}\n")
        #expect(top.hasPrefix("// 空\n{\n"))
        #expect(try parse(top).aliases == ["kc": "app:/x.app"])
    }

    @Test func testNewFileOnlyNonDefault() throws {
        var c = Config()
        c.hotkey = "alt+space"
        c.web.append(WebEngine(prefix: "gh", name: "GitHub", template: "https://github.com/search?q={query}"))
        let out = try ConfigWriter.render(c, original: nil)
        let r = try parse(out)
        #expect(r.hotkey == "alt+space")
        #expect(r.web == c.web)
        #expect(!(out.contains("\"files\"")))
        #expect(!(out.contains("clipboard_hotkey")))
    }

    @Test func testLegacyClipboardHotkeyUpdatedOnlyIfPresent() throws {
        let text = "{ \"clipboard_hotkey\": \"cmd+shift+v\" }"
        var c = try parse(text)
        c.clipboardHotkey = "cmd+alt+v"
        let out = try ConfigWriter.render(c, original: text)
        #expect(try parse(out).clipboardHotkey == "cmd+alt+v")
        #expect(out.contains("\"clipboard_hotkey\": \"cmd+alt+v\""))
    }

    @Test func testRoundTripAllFields() throws {
        var c = Config()
        c.translateBaseURL = "https://a.com/v1"; c.translateModel = "m\"x"; c.clipboardMaxItems = 800
        c.clipboardExcludeApps = ["com.a.b"]; c.keys["copy"] = "cmd+shift+c"; c.types["img2"] = ["raw"]
        c.recordOnly.removeAll { $0 == "Pods" }; c.shellNewTab = false; c.visibleRows = 10; c.fallbacks = [Fallback(name: "百度", run: "bd {q}")]
        let first = try ConfigWriter.render(c, original: nil)
        let r = try parse(first)
        #expect(r.translateModel == "m\"x"); #expect(r.clipboardMaxItems == 800)
        #expect(r.clipboardExcludeApps == ["com.a.b"]); #expect(r.keys == ["copy": "cmd+shift+c"])
        #expect(r.types["img2"] == ["raw"]); #expect(r.recordOnly == c.recordOnly)
        #expect(!(r.shellNewTab)); #expect(r.visibleRows == 10); #expect(r.fallbacks == [Fallback(name: "百度", run: "bd {q}")])
        #expect(try ConfigWriter.render(r, original: first) == first)
    }

    @Test func testBrokenFileNotOverwritten() throws {
        let dir = NSTemporaryDirectory() + "sou-cw-\(UUID().uuidString)"
        Paths.ensure(dir)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/config.jsonc"
        let broken = "{ \"hotkey\": \"cmd+space\" \n \"files\": {"
        try broken.write(toFile: path, atomically: true, encoding: .utf8)
        var c = Config(); c.hotkey = "alt+space"
        #expect(throws: (any Error).self) { try ConfigWriter.save(c, to: path) }
        #expect(try String(contentsOfFile: path, encoding: .utf8) == broken)
        #expect(throws: (any Error).self) { try ConfigWriter.render(c, original: "[1, 2]") }
    }

    @Test func testSaveWritesFile() throws {
        let dir = NSTemporaryDirectory() + "sou-cw-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let path = dir + "/config.jsonc"
        var c = Config(); c.visibleRows = 12
        try ConfigWriter.save(c, to: path)
        #expect(Config.load(path: path).0.visibleRows == 12)
        let files = try FileManager.default.contentsOfDirectory(atPath: dir)
        #expect(files == ["config.jsonc"])   // 临时文件没留下
    }
}
