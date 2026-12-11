import Foundation

/// 搜索模式：由输入开头或热键决定。
public enum Mode: String, Sendable, Codable, CaseIterable {
    case apps        // 直接打：app + 内置命令
    case files       // fd 开头
    case entries     // j 开头
    case clipboard   // ⌘⇧V 进入
    case web         // s / bd 等网页搜索
    case shell       // > 开头
    case browse      // / ~/ file:// 开头：路径浏览
    case process     // port / kill 开头：端口、进程
}

public enum ItemKind: String, Sendable, Codable {
    case app, file, folder, repo
    case entry          // 条目叶子
    case entryGroup     // 条目里有子项的节点
    case url            // 直接打开的网址
    case webSearch      // 网页搜索
    case shell          // > 命令
    case command        // 内置命令
    case clipboard      // 剪贴板历史一条
    case fallback       // 没结果时的回退
    case message        // 只展示信息，不能执行
    case calc           // 计算器结果
    case process        // 进程（port / kill）
    case typeHint       // 打 : 或 . 时的类型提示，↩ / Tab 补进输入框
}

/// 条目叶子的用法（`_do`）。
public enum EntryAction: String, Sendable, Codable {
    case paste, open, copy, run
    case exec   // 后台执行命令，不开终端
}

public enum Icon: Sendable, Equatable {
    case file(String)        // 用 NSWorkspace 取文件图标
    case symbol(String)      // SF Symbol 名
    case image(String)       // 本地图片路径（剪贴板缩略图）
    case none
}

/// 条目带的数据。动作按 kind + payload 决定。
public enum Payload: Sendable, Equatable {
    case path(String)                                     // app / 文件 / 文件夹 / 仓库
    case url(String)                                      // 网址、网页搜索
    case entry(path: [String], value: String, action: EntryAction)
    case entryGroup(path: [String])
    case shell(String)
    case command(String)                                  // 内置命令 id
    case clipboard(id: String)
    case route(mode: Mode, query: String)                 // 回退项：切到别的模式搜
    case calc(String)                                     // 计算结果（复制用的纯数字）
    case process(pid: Int32, name: String, path: String)
    case none
}

public struct Item: Identifiable, Sendable, Equatable {
    /// 稳定 id，学习排序用：如 "app:/Applications/WeChat.app"
    public var id: String
    public var kind: ItemKind
    public var title: String
    public var subtitle: String
    public var icon: Icon
    public var payload: Payload
    /// 标题里命中的字符下标（按 Character 计），用来高亮
    public var highlights: [Int]
    public var score: Int
    /// 置顶（查询绑定）
    public var latched: Bool
    /// 值是否保密（不在列表里显示原文）
    public var concealed: Bool
    /// 可选：右侧小字（时间、分支等）
    public var accessory: String

    public init(id: String, kind: ItemKind, title: String, subtitle: String = "", icon: Icon = .none,
                payload: Payload = .none, highlights: [Int] = [], score: Int = 0, latched: Bool = false,
                concealed: Bool = false, accessory: String = "") {
        self.id = id; self.kind = kind; self.title = title; self.subtitle = subtitle; self.icon = icon
        self.payload = payload; self.highlights = highlights; self.score = score; self.latched = latched
        self.concealed = concealed; self.accessory = accessory
    }

    /// 有本地路径的项返回路径
    public var path: String? {
        if case .path(let p) = payload { return p }
        if case .entry(_, let v, .open) = payload, v.hasPrefix("/") || v.hasPrefix("~") {
            return (v as NSString).expandingTildeInPath
        }
        return nil
    }

    public var isDirectory: Bool {
        switch kind {
        case .folder, .repo: return true
        case .entry:
            if let p = path { var d: ObjCBool = false; return FileManager.default.fileExists(atPath: p, isDirectory: &d) && d.boolValue }
            return false
        default: return false
        }
    }
}

/// 统一按键表里的动作。
public enum ActionKind: String, Sendable, CaseIterable {
    case primary        // ↩ 用它
    case reveal         // ⌘↩ 看它在哪
    case iterm          // ⌥↩ 在 iTerm 打开
    case copy           // ⌘C 复制
    case parent         // ⌘↑ 上一级
    case enter          // → 进去
    case preview        // ⌘Y 预览
    case delete         // ⌘⌫ 删除
    case copyName       // ⌥⌘C 复制名字
    // 只在操作列表里出现的
    case openWithMenu   // 打开方式…：列出系统认为能打开它的 app
    case openWith       // 用某 app 打开（参数：app 路径）
    case pastePlain     // 粘贴为纯文本
    case openLinks      // 打开链接
    case copyLinks      // 复制全部链接
    case translate      // 翻译
    case saveAsEntry    // 存为条目
    case quit, forceQuit
    case searchHere     // 在此文件夹里搜
    case excludeFromIndex
    case showValue      // 显示原文
    case setAlias
    case resetRank
    case newWindowShell // 新窗口执行
}

public struct ActionSpec: Sendable, Equatable {
    public var kind: ActionKind
    public var title: String
    public var shortcut: String      // 显示用，如 "⌘↩"
    public var argument: String?     // openWith 的 app 名等
    public var destructive: Bool

    public init(_ kind: ActionKind, _ title: String, _ shortcut: String = "", argument: String? = nil, destructive: Bool = false) {
        self.kind = kind; self.title = title; self.shortcut = shortcut; self.argument = argument; self.destructive = destructive
    }
}
