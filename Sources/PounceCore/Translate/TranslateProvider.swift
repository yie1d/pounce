import Foundation

/// 服务商预设。都走 OpenAI 兼容的 `/chat/completions`。
public struct TranslatePreset: Sendable, Equatable {
    public let id: String
    public let name: String
    public let baseURL: String
    public let model: String
    public let needsKey: Bool

    public static let all: [TranslatePreset] = [
        TranslatePreset(id: "deepseek", name: "DeepSeek", baseURL: "https://api.deepseek.com", model: "deepseek-chat", needsKey: true),
        TranslatePreset(id: "openai", name: "OpenAI", baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini", needsKey: true),
        TranslatePreset(id: "moonshot", name: "Kimi", baseURL: "https://api.moonshot.cn/v1", model: "moonshot-v1-8k", needsKey: true),
        TranslatePreset(id: "qwen", name: "通义千问", baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1", model: "qwen-turbo", needsKey: true),
        TranslatePreset(id: "zhipu", name: "智谱 GLM", baseURL: "https://open.bigmodel.cn/api/paas/v4", model: "glm-4-flash", needsKey: true),
        TranslatePreset(id: "ollama", name: "Ollama 本地", baseURL: "http://localhost:11434/v1", model: "qwen2.5", needsKey: false),
        TranslatePreset(id: "custom", name: "自定义（OpenAI 兼容）", baseURL: "", model: "", needsKey: false),
    ]

    /// 找不到时当作自定义（不替用户猜一个外部地址）
    public static func find(_ id: String) -> TranslatePreset {
        all.first { $0.id == id } ?? all[all.count - 1]
    }
}

/// 一次请求用到的服务商设置（来自 Config）。API Key 不在这里。
public struct TranslateSettings: Sendable, Equatable {
    public var preset: TranslatePreset
    public var baseURL: String
    public var model: String
    /// 首选目标语言（Config.translateTarget）
    public var preferred: TranslateLanguage

    public init(preset: TranslatePreset, baseURL: String, model: String, preferred: TranslateLanguage = .simplifiedChinese) {
        self.preset = preset; self.baseURL = baseURL; self.model = model; self.preferred = preferred
    }

    /// 地址、模型没填就用预设默认值
    public init(config: Config) {
        let p = TranslatePreset.find(config.translateProvider)
        let url = config.translateBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = config.translateModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let target = TranslateLanguage(rawValue: config.translateTarget) ?? .simplifiedChinese
        self.init(preset: p, baseURL: url.isEmpty ? p.baseURL : url, model: model.isEmpty ? p.model : model,
                  preferred: target == .auto ? .simplifiedChinese : target)
    }

    /// 显示名：预设名；自定义时用地址的主机名
    public var displayName: String {
        if preset.id == "custom", let host = URL(string: baseURL.trimmingCharacters(in: .whitespaces))?.host, !host.isEmpty { return host }
        return preset.name
    }

    public var trimmedModel: String { model.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 规范成完整的 `/chat/completions` 地址。可以填 host、host/v1 或完整地址；只有本机能用 http。
    public func endpointURL() throws -> URL {
        var text = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw TranslateError.invalidBaseURL }
        while text.hasSuffix("/") { text.removeLast() }
        if !text.hasSuffix("/chat/completions") { text += "/chat/completions" }
        guard let url = URL(string: text), let scheme = url.scheme?.lowercased(),
              let host = url.host?.lowercased(), !host.isEmpty else { throw TranslateError.invalidBaseURL }
        switch scheme {
        case "https": return url
        case "http" where Self.localHosts.contains(host): return url
        case "http": throw TranslateError.insecureBaseURL
        default: throw TranslateError.invalidBaseURL
        }
    }

    static let localHosts: Set<String> = ["localhost", "127.0.0.1", "::1", "[::1]"]
}

public enum TranslateError: LocalizedError, Equatable, Sendable {
    case emptyText
    case invalidBaseURL
    case insecureBaseURL
    case missingModel
    case missingAPIKey
    case http(status: Int, message: String?)
    case invalidResponse
    case emptyResult
    case timeout
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .emptyText: return "没有要翻译的文字。"
        case .invalidBaseURL: return "接口地址无效，请填类似 https://api.deepseek.com 的地址。"
        case .insecureBaseURL: return "为保护 API Key，非本机地址必须用 https。"
        case .missingModel: return "请填写模型名称。"
        case .missingAPIKey: return "请先在设置里填 API Key。"
        case .http(let status, let message):
            let hint: String
            switch status {
            case 200: hint = "服务商返回了错误"
            case 400: hint = "请求参数不对（模型名称可能有误）"
            case 401, 403: hint = "API Key 无效或没有权限"
            case 402: hint = "账户余额不足"
            case 404: hint = "接口地址或模型名称不正确"
            case 429: hint = "请求太频繁或额度用完了"
            case 500...599: hint = "服务商暂时不可用"
            default: hint = "请求失败"
            }
            if let message, !message.isEmpty { return "\(hint)（HTTP \(status)）：\(message)" }
            return "\(hint)（HTTP \(status)）。"
        case .invalidResponse: return "服务商返回的数据认不出来，请确认它兼容 OpenAI 接口。"
        case .emptyResult: return "服务商没有返回译文。"
        case .timeout: return "请求超时，服务商没有响应。请检查网络和接口地址。"
        case .network(let m): return "网络请求失败：\(m)"
        }
    }
}
