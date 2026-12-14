import Foundation

/// 构建 `/chat/completions` 请求、解析响应。纯函数，方便测试。
public enum TranslateAPI {
    public static let timeout: TimeInterval = 30
    /// 单次原文上限，防止误选整篇文档
    public static let maxSourceChars = 8_000
    public static let temperature = 0.2

    public static func translationRequest(settings: TranslateSettings, apiKey: String?, text: String,
                                          source: TranslateLanguage, target: TranslateLanguage,
                                          stream: Bool, timeout: TimeInterval = timeout) throws -> URLRequest {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { throw TranslateError.emptyText }
        let messages = [
            ["role": "system", "content": systemPrompt(source: source, target: target)],
            ["role": "user", "content": String(t.prefix(maxSourceChars))],
        ]
        return try makeRequest(settings, apiKey, messages, stream: stream, maxTokens: nil, timeout: timeout)
    }

    /// 测试连接：极短的非流式请求
    public static func connectionTestRequest(settings: TranslateSettings, apiKey: String?,
                                             timeout: TimeInterval = timeout) throws -> URLRequest {
        try makeRequest(settings, apiKey, [["role": "user", "content": "Reply with OK."]], stream: false, maxTokens: 8, timeout: timeout)
    }

    public static func systemPrompt(source: TranslateLanguage, target: TranslateLanguage) -> String {
        let from = source == .auto ? "the source language" : source.promptName
        return "You are a professional translation engine. Translate the user's text from \(from) into \(target.promptName). "
            + "Output only the translation. Keep the original formatting, line breaks, code, URLs and proper nouns. "
            + "Do not add explanations, notes or quotes."
    }

    static func makeRequest(_ s: TranslateSettings, _ apiKey: String?, _ messages: [[String: String]],
                            stream: Bool, maxTokens: Int?, timeout: TimeInterval) throws -> URLRequest {
        let url = try s.endpointURL()
        let model = s.trimmedModel
        guard !model.isEmpty else { throw TranslateError.missingModel }
        let key = apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if s.preset.needsKey, key.isEmpty { throw TranslateError.missingAPIKey }
        var body: [String: Any] = ["model": model, "messages": messages, "stream": stream, "temperature": temperature]
        if let maxTokens { body["max_tokens"] = maxTokens }
        var r = URLRequest(url: url, timeoutInterval: timeout)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(stream ? "text/event-stream" : "application/json", forHTTPHeaderField: "Accept")
        if !key.isEmpty { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        return r
    }

    public enum StreamEvent: Equatable, Sendable {
        case delta(String)
        case done
        case ignored
    }

    /// 解析一行 SSE。只看 `data:` 行，注释、空行、event: 都忽略。
    public static func parseStreamLine(_ line: String) throws -> StreamEvent {
        let t = line.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("data:") else { return .ignored }
        let payload = t.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard !payload.isEmpty else { return .ignored }
        guard let chunk = try? JSONDecoder().decode(StreamChunk.self, from: Data(payload.utf8)) else {
            throw TranslateError.invalidResponse
        }
        if let m = chunk.error?.message { throw TranslateError.http(status: 200, message: String(m.prefix(200))) }
        let c = chunk.choices?.first?.delta?.content ?? ""
        return c.isEmpty ? .ignored : .delta(c)
    }

    /// 非流式响应的正文
    public static func parseCompletion(_ data: Data) throws -> String {
        guard let r = try? JSONDecoder().decode(CompletionResponse.self, from: data) else { throw TranslateError.invalidResponse }
        if let m = r.error?.message { throw TranslateError.http(status: 200, message: String(m.prefix(200))) }
        guard let c = r.choices?.first?.message?.content else { throw TranslateError.emptyResult }
        return c
    }

    /// 从错误响应体里取服务商的说明，最多 200 字
    public static func errorMessage(from data: Data) -> String? {
        if let e = try? JSONDecoder().decode(ErrorEnvelope.self, from: data),
           let m = e.error?.message ?? e.message, !m.isEmpty {
            return String(m.prefix(200))
        }
        let text = String(decoding: data.prefix(200), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    struct APIError: Decodable { let message: String? }
    struct StreamChunk: Decodable {
        struct Choice: Decodable {
            struct Delta: Decodable { let content: String? }
            let delta: Delta?
        }
        let choices: [Choice]?
        let error: APIError?
    }
    struct CompletionResponse: Decodable {
        struct Choice: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
        }
        let choices: [Choice]?
        let error: APIError?
    }
    struct ErrorEnvelope: Decodable {
        let error: APIError?
        let message: String?
    }
}
