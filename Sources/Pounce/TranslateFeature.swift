import AppKit
import PounceCore

/// 翻译（⌘⇧D 翻译选中文字，⌘⇧F 打开翻译小窗）。
/// API Key 存钥匙串：Keychain.get("translate.apiKey")
@MainActor
final class TranslateFeature {
    static let keyAccount = "translate.apiKey"

    private var engine: Engine?
    private(set) lazy var history = TranslateHistory()
    let client = TranslateClient()
    private var window: TranslatorWindow?

    var settings: TranslateSettings { TranslateSettings(config: engine?.config ?? Config()) }
    var apiKey: String? { Keychain.get(Self.keyAccount) }

    func start(engine: Engine) { self.engine = engine }

    private var win: TranslatorWindow {
        if let w = window { return w }
        let w = TranslatorWindow(feature: self)
        window = w
        return w
    }

    func translateSelection() {
        guard Paster.isTrusted(prompt: false) else {
            _ = Paster.isTrusted(prompt: true)
            win.showInput(message: "读选中文字需要「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能 → 打开 Pounce。也可以在上面直接输入原文，按 ↩ 翻译。")
            return
        }
        Task { @MainActor in
            if let text = await TranslatorSelection.read() {
                win.translate(text)
            } else {
                win.showInput(message: "没读到选中文字。可以在上面直接输入原文，按 ↩ 翻译。")
            }
        }
    }

    func showWindow() { win.showLast() }

    /// 开着的翻译小窗（没建过或没开着返回 nil）
    var windowIfOpen: TranslatorWindow? { window?.panel.isVisible == true ? window : nil }

    func translate(text: String) { win.translate(text) }

    /// 设置页的「测试连接」：用当前配置发一条很短的请求。成功回调 nil，失败回调错误说明。
    func testConnection(config: Config, apiKey: String?, completion: @escaping @MainActor (String?) -> Void) {
        let s = TranslateSettings(config: config)
        let client = self.client
        Task { @MainActor in
            do {
                _ = try await client.testConnection(settings: s, apiKey: apiKey)
                completion(nil)
            } catch is CancellationError {
                completion("已取消")
            } catch {
                completion(error.localizedDescription)
            }
        }
    }

    /// 服务商预设：(id, 显示名, 默认地址, 默认模型, 要不要 Key)
    static let presets: [(id: String, name: String, baseURL: String, model: String, needsKey: Bool)] =
        TranslatePreset.all.map { ($0.id, $0.name, $0.baseURL, $0.model, $0.needsKey) }

    func clearHistory() {
        do { try history.clear() } catch { NSLog("Pounce: 清空翻译记录失败：%@", error.localizedDescription) }
        window?.historyCleared()
    }
}
