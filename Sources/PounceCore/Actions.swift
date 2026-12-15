import Foundation

/// 统一按键表：一个键在哪都是同一个意思；这一类没有这个动作时返回 nil（底栏不显示，按了不动）。
public enum Actions {
    /// 每种按键在这一项上的含义；nil 表示这一类没有这个键。
    public static func title(_ a: ActionKind, for item: Item) -> String? {
        switch a {
        case .primary:
            switch item.kind {
            case .app: return "打开"
            case .file, .folder, .repo: return "打开"
            case .entry:
                if case .entry(_, _, let act) = item.payload {
                    switch act { case .paste: return "粘贴"; case .open: return "打开"; case .copy: return "复制"; case .run: return "执行"; case .exec: return "后台执行" }
                }
                return nil
            case .entryGroup: return "进去"
            case .url, .webSearch: return "打开"
            case .shell: return "执行"
            case .command: return "执行"
            case .clipboard: return "粘贴"
            case .calc: return "复制结果"
            case .process: return "结束进程"
            case .typeHint: return "补全"
            case .fallback: return "搜"
            case .message:
                if case .command = item.payload { return "打开" }
                return nil
            }
        case .reveal:
            switch item.kind {
            case .app, .file, .folder, .repo: return "在访达显示"
            case .entry: return item.path != nil ? "在访达显示" : nil
            case .clipboard: if case .file = item.icon { return "在访达显示" }; return nil   // 只有文件类用 .file 图标
            case .process: if case .process(_, _, let p) = item.payload, !p.isEmpty { return "在访达显示" }; return nil
            case .shell: return "后台执行"
            default: return nil
            }
        case .iterm:
            switch item.kind {
            case .file, .folder, .repo: return "在终端打开"
            case .entry:
                if case .entry(_, _, .exec) = item.payload { return "在终端执行" }
                return item.isDirectory ? "在终端打开" : nil
            case .shell: return "新窗口执行"
            default: return nil
            }
        case .copy:
            switch item.kind {
            case .app, .file, .folder, .repo: return "复制路径"
            case .entry: return "复制"
            case .url, .webSearch: return "复制网址"
            case .shell: return "复制命令"
            case .clipboard: return "复制"
            case .calc: return "复制结果"
            case .process: return "复制 PID"
            default: return nil
            }
        case .parent:
            switch item.kind {
            case .app, .file, .folder, .repo: return "上一级"
            case .entry, .entryGroup: return "上一层"
            default: return nil
            }
        case .enter:
            switch item.kind {
            case .folder, .repo, .entryGroup: return "进去"
            default: return nil
            }
        case .preview:
            switch item.kind {
            case .file, .folder, .repo, .app: return "预览"
            case .clipboard: return "看全文"
            default: return nil
            }
        case .delete:
            switch item.kind {
            case .file, .folder: return "移到废纸篓"
            case .clipboard: return "删除"
            case .process: return "结束进程"
            default: return nil
            }
        case .copyName:
            switch item.kind {
            case .app, .file, .folder, .repo, .entry, .entryGroup: return "复制名字"
            default: return nil
            }
        default:
            return nil
        }
    }

    public static let shortcuts: [ActionKind: String] = [
        .primary: "↩", .reveal: "⌘↩", .iterm: "⌥↩", .copy: "⌘C", .parent: "⌘↑", .enter: "→",
        .preview: "⌘Y", .delete: "⌘⌫", .copyName: "⌥⌘C",
    ]

    /// 底栏显示的几个键
    public static func footer(for item: Item) -> [ActionSpec] {
        [.primary, .copy, .reveal, .iterm].compactMap { a in
            title(a, for: item).map { ActionSpec(a, $0, shortcuts[a] ?? "") }
        } + [ActionSpec(.setAlias, "操作", "⌘O")]   // 只用来在底栏显示「操作 ⌘O」
    }

    /// ⌘O 操作列表里的全部动作
    public static func all(for item: Item, config: Config) -> [ActionSpec] {
        var out: [ActionSpec] = []
        for a in [ActionKind.primary, .reveal, .iterm, .copy, .copyName, .enter, .parent, .preview] {
            if let t = title(a, for: item) { out.append(ActionSpec(a, t, shortcuts[a] ?? "")) }
        }
        switch item.kind {
        case .app:
            out.append(ActionSpec(.quit, "退出"))
            out.append(ActionSpec(.forceQuit, "强制退出", destructive: true))
        case .folder, .repo:
            out.append(ActionSpec(.openWithMenu, "打开方式…"))
            out.append(ActionSpec(.searchHere, "在此文件夹里搜"))
            out.append(ActionSpec(.excludeFromIndex, "从索引排除"))
        case .file:
            out.append(ActionSpec(.openWithMenu, "打开方式…"))
        case .entry:
            if item.concealed { out.append(ActionSpec(.showValue, "显示原文")) }
        case .process:
            out.append(ActionSpec(.forceQuit, "强制结束（kill -9）", destructive: true))
        case .clipboard:
            out.append(ActionSpec(.pastePlain, "粘贴为纯文本"))
            out.append(ActionSpec(.openLinks, "打开链接"))
            out.append(ActionSpec(.copyLinks, "复制全部链接"))
            if config.isEnabled("translate") { out.append(ActionSpec(.translate, "翻译")) }
            out.append(ActionSpec(.saveAsEntry, "存为条目"))
        default: break
        }
        if let d = title(.delete, for: item) { out.append(ActionSpec(.delete, d, shortcuts[.delete] ?? "", destructive: true)) }
        switch item.kind {
        case .app, .file, .folder, .repo, .entry, .entryGroup, .command:
            out.append(ActionSpec(.setAlias, "起别名", "⌥⌘A"))
            out.append(ActionSpec(.resetRank, "重置排名"))
        default: break
        }
        return out
    }
}
