import Foundation
import NaturalLanguage

/// 翻译语言。rawValue 是 BCP 47 代码，也是 Config.translateTarget 的取值。
public enum TranslateLanguage: String, CaseIterable, Codable, Sendable {
    case auto
    case simplifiedChinese = "zh-Hans"
    case traditionalChinese = "zh-Hant"
    case english = "en"
    case japanese = "ja"
    case korean = "ko"
    case french = "fr"
    case german = "de"
    case spanish = "es"
    case russian = "ru"
    case portuguese = "pt"
    case italian = "it"
    case vietnamese = "vi"
    case thai = "th"
    case arabic = "ar"

    /// 能当目标语言的（不含 auto）
    public static var concrete: [TranslateLanguage] { allCases.filter { $0 != .auto } }

    public var displayName: String {
        switch self {
        case .auto: return "自动"
        case .simplifiedChinese: return "简体中文"
        case .traditionalChinese: return "繁体中文"
        case .english: return "英语"
        case .japanese: return "日语"
        case .korean: return "韩语"
        case .french: return "法语"
        case .german: return "德语"
        case .spanish: return "西班牙语"
        case .russian: return "俄语"
        case .portuguese: return "葡萄牙语"
        case .italian: return "意大利语"
        case .vietnamese: return "越南语"
        case .thai: return "泰语"
        case .arabic: return "阿拉伯语"
        }
    }

    /// 写进提示词的英文名，模型对英文名理解最稳
    public var promptName: String {
        switch self {
        case .auto: return "the detected language"
        case .simplifiedChinese: return "Simplified Chinese"
        case .traditionalChinese: return "Traditional Chinese"
        case .english: return "English"
        case .japanese: return "Japanese"
        case .korean: return "Korean"
        case .french: return "French"
        case .german: return "German"
        case .spanish: return "Spanish"
        case .russian: return "Russian"
        case .portuguese: return "Portuguese"
        case .italian: return "Italian"
        case .vietnamese: return "Vietnamese"
        case .thai: return "Thai"
        case .arabic: return "Arabic"
        }
    }

    /// 朗读用的语言代码
    public var speechCode: String? {
        switch self {
        case .auto: return nil
        case .simplifiedChinese: return "zh-CN"
        case .traditionalChinese: return "zh-TW"
        case .english: return "en-US"
        default: return rawValue
        }
    }

    public var isChinese: Bool { self == .simplifiedChinese || self == .traditionalChinese }

    init?(nl: NLLanguage) {
        guard let l = TranslateLanguage(rawValue: nl.rawValue), l != .auto else { return nil }
        self = l
    }

    /// 识别语言；认不出或不在列表里返回 nil
    public static func detect(_ text: String) -> TranslateLanguage? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let r = NLLanguageRecognizer()
        r.languageConstraints = concrete.map { NLLanguage(rawValue: $0.rawValue) }
        r.processString(t)
        return r.dominantLanguage.flatMap { TranslateLanguage(nl: $0) }
    }

    /// 目标语言：指定了就用指定的；自动时，原文不是首选语言就译成首选语言，
    /// 原文已是首选语言就译成备选（首选英语时备选简体中文，否则英语）。中文简繁算同一种。
    public static func resolveTarget(requested: TranslateLanguage, detected: TranslateLanguage?,
                                     preferred: TranslateLanguage) -> TranslateLanguage {
        if requested != .auto { return requested }
        let pref = preferred == .auto ? .simplifiedChinese : preferred
        let fallback: TranslateLanguage = pref == .english ? .simplifiedChinese : .english
        guard let detected else { return pref }
        let same = detected == pref || (detected.isChinese && pref.isChinese)
        return same ? fallback : pref
    }
}
