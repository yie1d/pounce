import Foundation
import Testing
@testable import PounceCore

/// 端到端：对本机假的 OpenAI 兼容服务跑。没设 POUNCE_FAKE_LLM（如 http://127.0.0.1:18765/v1）就跳过。
@Suite(.enabled(if: ProcessInfo.processInfo.environment["POUNCE_FAKE_LLM"] != nil))
struct TranslateClientTests {
    let base = ProcessInfo.processInfo.environment["POUNCE_FAKE_LLM"] ?? ""
    let client = TranslateClient(timeout: 1.5)

    func settings(_ model: String = "ok", url: String? = nil) -> TranslateSettings {
        TranslateSettings(preset: TranslatePreset.find("custom"), baseURL: url ?? base, model: model)
    }

    func run(_ s: TranslateSettings, key: String? = "k") async -> (pieces: [String], error: Error?) {
        var pieces: [String] = []
        do {
            for try await p in client.translate(text: "hello world", source: .auto, target: .simplifiedChinese, settings: s, apiKey: key) {
                pieces.append(p)
            }
            return (pieces, nil)
        } catch { return (pieces, error) }
    }

    @Test func streams() async {
        let r = await run(settings())
        #expect(r.error == nil)
        #expect(r.pieces.count > 1)
        #expect(r.pieces.joined() == "译:hello world")
    }

    @Test func streamErrorChunk() async {
        let r = await run(settings("err"))
        #expect(r.pieces.count == 1)
        #expect((r.error as? TranslateError) == .http(status: 200, message: "upstream exploded"))
    }

    @Test func connectionOK() async throws {
        let t = try await client.testConnection(settings: settings(), apiKey: "k")
        #expect(t < 1.5)
    }

    @Test func connection401() async {
        await #expect(throws: TranslateError.http(status: 401, message: "invalid api key")) {
            try await client.testConnection(settings: settings(), apiKey: "bad")
        }
        let r = await run(settings(), key: "bad")
        #expect((r.error as? TranslateError) == .http(status: 401, message: "invalid api key"))
    }

    @Test func connection404() async {
        let wrong = base.replacingOccurrences(of: "/v1", with: "/v2")
        await #expect(throws: TranslateError.http(status: 404, message: "no such route")) {
            try await client.testConnection(settings: settings(url: wrong), apiKey: "k")
        }
    }

    @Test func connectionTimeout() async {
        await #expect(throws: TranslateError.timeout) {
            try await client.testConnection(settings: settings("slow"), apiKey: "k")
        }
    }

    @Test func connectionRefused() async {
        await #expect {
            try await client.testConnection(settings: settings(url: "http://127.0.0.1:1/v1"), apiKey: "k")
        } throws: { e in
            if case .network = e as? TranslateError { return true }
            return false
        }
    }
}
