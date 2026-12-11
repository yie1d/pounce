import Foundation
import Testing
@testable import PounceCore

@Suite struct TranslateEndpointTests {
    func s(_ url: String, preset: String = "custom", model: String = "m") -> TranslateSettings {
        TranslateSettings(preset: TranslatePreset.find(preset), baseURL: url, model: model)
    }

    @Test func appendsChatCompletions() throws {
        #expect(try s("https://api.deepseek.com").endpointURL().absoluteString == "https://api.deepseek.com/chat/completions")
        #expect(try s("https://api.openai.com/v1/").endpointURL().absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(try s(" https://x.com/v1/chat/completions ").endpointURL().absoluteString == "https://x.com/v1/chat/completions")
        #expect(try s("https://x.com/v1///").endpointURL().absoluteString == "https://x.com/v1/chat/completions")
    }

    @Test func httpOnlyForLocalhost() throws {
        #expect(try s("http://localhost:11434/v1").endpointURL().absoluteString == "http://localhost:11434/v1/chat/completions")
        #expect(try s("http://127.0.0.1:8080").endpointURL().host == "127.0.0.1")
        #expect(throws: TranslateError.insecureBaseURL) { try s("http://api.example.com/v1").endpointURL() }
        #expect(throws: TranslateError.invalidBaseURL) { try s("").endpointURL() }
        #expect(throws: TranslateError.invalidBaseURL) { try s("ftp://x.com").endpointURL() }
        #expect(throws: TranslateError.invalidBaseURL) { try s("api.deepseek.com").endpointURL() }
    }

    @Test func settingsFromConfigFallBackToPreset() {
        var c = Config()
        c.translateProvider = "deepseek"
        let a = TranslateSettings(config: c)
        #expect(a.baseURL == "https://api.deepseek.com" && a.model == "deepseek-chat" && a.preferred == .simplifiedChinese)
        c.translateProvider = "nope"
        c.translateBaseURL = "https://api.example.com/v1"
        c.translateModel = "deepseek/deepseek-flash"
        c.translateTarget = "en"
        let b = TranslateSettings(config: c)
        #expect(b.preset.id == "custom" && b.model == "deepseek/deepseek-flash" && b.preferred == .english)
        #expect(b.displayName == "api.example.com")
        #expect(TranslatePreset.all.map(\.id) == ["deepseek", "openai", "moonshot", "qwen", "zhipu", "ollama", "custom"])
    }
}

@Suite struct TranslateRequestTests {
    let custom = TranslateSettings(preset: TranslatePreset.find("custom"), baseURL: "https://x.com/v1", model: " gpt ")

    func body(_ r: URLRequest) throws -> [String: Any] {
        let data = try #require(r.httpBody)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    @Test func translationBody() throws {
        let long = String(repeating: "a", count: 9000)
        let r = try TranslateAPI.translationRequest(settings: custom, apiKey: " k1 ", text: "  " + long + "\n",
                                                    source: .auto, target: .english, stream: true)
        #expect(r.httpMethod == "POST")
        #expect(r.timeoutInterval == 30)
        #expect(r.value(forHTTPHeaderField: "Authorization") == "Bearer k1")
        #expect(r.value(forHTTPHeaderField: "Accept") == "text/event-stream")
        let b = try body(r)
        #expect(b["model"] as? String == "gpt")
        #expect(b["stream"] as? Bool == true)
        #expect(b["temperature"] as? Double == 0.2)
        #expect(b["max_tokens"] == nil)
        let msgs = try #require(b["messages"] as? [[String: String]])
        #expect(msgs.count == 2 && msgs[0]["role"] == "system" && msgs[1]["role"] == "user")
        #expect(msgs[1]["content"]?.count == 8000)
        let sys = msgs[0]["content"] ?? ""
        #expect(sys.contains("into English") && sys.contains("Output only the translation"))
        #expect(sys.contains("line breaks, code, URLs and proper nouns"))
    }

    @Test func connectionTestBody() throws {
        let r = try TranslateAPI.connectionTestRequest(settings: custom, apiKey: nil)
        #expect(r.value(forHTTPHeaderField: "Authorization") == nil)
        let b = try body(r)
        #expect(b["stream"] as? Bool == false && b["max_tokens"] as? Int == 8)
    }

    @Test func validation() {
        #expect(throws: TranslateError.emptyText) {
            try TranslateAPI.translationRequest(settings: custom, apiKey: nil, text: " \n", source: .auto, target: .english, stream: true)
        }
        let noModel = TranslateSettings(preset: TranslatePreset.find("custom"), baseURL: "https://x.com", model: " ")
        #expect(throws: TranslateError.missingModel) { try TranslateAPI.connectionTestRequest(settings: noModel, apiKey: nil) }
        let ds = TranslateSettings(preset: TranslatePreset.find("deepseek"), baseURL: "https://api.deepseek.com", model: "deepseek-chat")
        #expect(throws: TranslateError.missingAPIKey) { try TranslateAPI.connectionTestRequest(settings: ds, apiKey: "  ") }
    }
}

@Suite struct TranslateParseTests {
    @Test func streamLines() throws {
        #expect(try TranslateAPI.parseStreamLine(#"data: {"choices":[{"delta":{"content":"你好"}}]}"#) == .delta("你好"))
        #expect(try TranslateAPI.parseStreamLine(#"data:{"choices":[{"delta":{"role":"assistant"}}]}"#) == .ignored)
        #expect(try TranslateAPI.parseStreamLine("data: [DONE]") == .done)
        #expect(try TranslateAPI.parseStreamLine("") == .ignored)
        #expect(try TranslateAPI.parseStreamLine(": keep-alive") == .ignored)
        #expect(try TranslateAPI.parseStreamLine("event: message") == .ignored)
        #expect(throws: TranslateError.invalidResponse) { try TranslateAPI.parseStreamLine("data: {oops") }
        #expect(throws: TranslateError.http(status: 200, message: "quota exceeded")) {
            try TranslateAPI.parseStreamLine(#"data: {"error":{"message":"quota exceeded"}}"#)
        }
    }

    @Test func completion() throws {
        #expect(try TranslateAPI.parseCompletion(Data(#"{"choices":[{"message":{"content":"OK"}}]}"#.utf8)) == "OK")
        #expect(throws: TranslateError.emptyResult) { try TranslateAPI.parseCompletion(Data(#"{"choices":[]}"#.utf8)) }
        #expect(throws: TranslateError.invalidResponse) { try TranslateAPI.parseCompletion(Data("<html>".utf8)) }
    }

    @Test func errorMessages() {
        #expect(TranslateAPI.errorMessage(from: Data(#"{"error":{"message":"bad key"}}"#.utf8)) == "bad key")
        #expect(TranslateAPI.errorMessage(from: Data(#"{"message":"no route"}"#.utf8)) == "no route")
        #expect(TranslateAPI.errorMessage(from: Data("Not Found".utf8)) == "Not Found")
        #expect(TranslateAPI.errorMessage(from: Data()) == nil)
        #expect(TranslateAPI.errorMessage(from: Data(String(repeating: "x", count: 500).utf8))?.count == 200)

        #expect(TranslateError.http(status: 401, message: "bad key").errorDescription == "API Key 无效或没有权限（HTTP 401）：bad key")
        #expect(TranslateError.http(status: 404, message: nil).errorDescription == "接口地址或模型名称不正确（HTTP 404）。")
        #expect(TranslateError.http(status: 429, message: nil).errorDescription?.hasPrefix("请求太频繁") == true)
        #expect(TranslateError.http(status: 503, message: nil).errorDescription?.hasPrefix("服务商暂时不可用") == true)
        #expect(TranslateError.http(status: 402, message: nil).errorDescription?.hasPrefix("账户余额不足") == true)
        #expect(TranslateError.http(status: 418, message: nil).errorDescription?.hasPrefix("请求失败") == true)
        #expect(TranslateError.http(status: 200, message: "boom").errorDescription == "服务商返回了错误（HTTP 200）：boom")
        #expect(TranslateError.insecureBaseURL.errorDescription?.contains("https") == true)
    }
}

@Suite struct TranslateLanguageTests {
    @Test func resolveTarget() {
        let r = TranslateLanguage.resolveTarget
        #expect(r(.auto, .english, .simplifiedChinese) == .simplifiedChinese)
        #expect(r(.auto, .simplifiedChinese, .simplifiedChinese) == .english)
        #expect(r(.auto, .traditionalChinese, .simplifiedChinese) == .english)
        #expect(r(.auto, nil, .simplifiedChinese) == .simplifiedChinese)
        #expect(r(.auto, .english, .english) == .simplifiedChinese)
        #expect(r(.auto, .japanese, .auto) == .simplifiedChinese)
        #expect(r(.french, .simplifiedChinese, .simplifiedChinese) == .french)
    }

    @Test func detect() {
        #expect(TranslateLanguage.detect("这是一段用来测试语言识别的中文句子。") == .simplifiedChinese)
        #expect(TranslateLanguage.detect("This is an English sentence used for language detection.") == .english)
        #expect(TranslateLanguage.detect("   ") == nil)
    }
}

@Suite struct TranslateHistoryTests {
    func tmpFile() -> String {
        let d = NSTemporaryDirectory() + "sou-translate-test-" + UUID().uuidString
        return d + "/translations.json"
    }

    @Test func limitDedupAndPermissions() throws {
        let f = tmpFile()
        defer { try? FileManager.default.removeItem(atPath: (f as NSString).deletingLastPathComponent) }
        let h = TranslateHistory(file: f)
        for i in 0..<205 {
            try h.add(TranslateRecord(source: "s\(i)", result: "r\(i)", sourceLanguage: .english, target: .simplifiedChinese, provider: "p"))
        }
        #expect(h.all.count == 200)
        #expect(h.latest?.source == "s204")
        #expect(h.all.last?.source == "s5")
        // 同一原文 + 目标语言只留最新
        try h.add(TranslateRecord(source: "s10", result: "new", sourceLanguage: .english, target: .simplifiedChinese, provider: "p"))
        #expect(h.all.count == 200 && h.latest?.result == "new")
        #expect(h.all.filter { $0.source == "s10" }.count == 1)

        let perm = try FileManager.default.attributesOfItem(atPath: f)[.posixPermissions] as? Int
        #expect(perm == 0o600)
        // 重新读回
        let h2 = TranslateHistory(file: f)
        #expect(h2.all.count == 200 && h2.latest?.result == "new")
        try h2.clear()
        #expect(TranslateHistory(file: f).all.isEmpty)
    }
}
