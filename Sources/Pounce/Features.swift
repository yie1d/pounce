import AppKit
import PounceCore
@preconcurrency import UserNotifications

/// 各功能的入口。主面板、菜单栏、热键都通过这里调用，功能自己的代码放在各自文件里。
@MainActor
final class Features {
    static let shared = Features()

    var engine: Engine!
    var panel: PanelController!

    let clipboard = ClipboardFeature()
    let translate = TranslateFeature()
    let preview = Previewer()
    let settings = SettingsFeature()
    let files = FilesFeature()
    let screenshot = ScreenshotFeature()
    let update = UpdateFeature()
    let dockLock = DockLockFeature()
    let menubar = MenuBarFeature()

    /// 系统通知（面板已经关了时用）
    func notify(_ text: String) {
        let c = UNUserNotificationCenter.current()
        c.requestAuthorization(options: [.alert]) { ok, _ in
            guard ok else { return }
            let content = UNMutableNotificationContent()
            content.title = "Pounce"
            content.body = text
            c.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }

    static let configTemplate = """
    // Pounce 配置。存盘马上生效。设置窗口改的也是这个文件。
    {
      "hotkey": "cmd+space",
      "prefixes": { "files": "fd", "entries": "j", "shell": ">" },
      "web": [
        { "prefix": "s", "name": "Google", "url": "https://www.google.com/search?q={query}" },
        { "prefix": "bd", "name": "百度", "url": "https://www.baidu.com/s?wd={query}" },
      ],
    }

    """

    static let entriesTemplate = """
    // Pounce 条目。在面板里打 j 开头搜。存盘马上生效。
    //
    // 规则：
    //   字典 = 一层，字符串 = 值。可以一直往下嵌套。
    //   _do   值的用法：paste（粘贴，默认）/ open（打开目录或网址）/ copy（只复制）/ run（在终端执行）/ exec（后台执行，不开终端，不等它跑完，也不提示结果）。
    //         写在哪一层，下面都跟着用；离值最近的那个说了算。
    //   _desc 列表里显示的说明。
    //   _v    值本身。要给单个值写 _do 或 _desc 时用：{ "_v": "...", "_do": "copy" }
    //   _ 开头的键是设置，不会出现在列表里。名字里不能有空格。
    //   也可以在面板里打：j add url/new https://...
    //
    // 注意：这个文件是明文，别放进 git 或网盘同步。
    {
    }

    """
}
