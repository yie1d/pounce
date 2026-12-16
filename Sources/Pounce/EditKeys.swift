import AppKit
import Carbon

/// 输入框的常用编辑键。Pounce 是菜单栏 app，默认没有主菜单，⌘A ⌘C ⌘V ⌘X ⌘Z 送不到输入框。
/// 两层：启动时装一个看不见的「编辑」主菜单（弹窗、设置窗口靠它）；
/// 不抢焦点的面板（主面板、剪贴板窗口、翻译小窗、预览）在自己的按键钩子里调 handle，不靠主菜单。
@MainActor
enum EditKeys {
    /// 处理了返回 true。窗口里当前没有文本输入（第一响应者不是文本视图）时返回 false
    static func handle(_ e: NSEvent, in window: NSWindow?) -> Bool {
        guard let tv = window?.firstResponder as? NSTextView else { return false }
        if tv.hasMarkedText() { return false }   // 输入法组字时交给输入法
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (Int(e.keyCode), mods) {
        case (kVK_ANSI_A, [.command]): tv.selectAll(nil)
        case (kVK_ANSI_C, [.command]): tv.copy(nil)
        case (kVK_ANSI_V, [.command]): tv.paste(nil)
        case (kVK_ANSI_X, [.command]): tv.cut(nil)
        case (kVK_ANSI_Z, [.command]): tv.undoManager?.undo()
        case (kVK_ANSI_Z, [.command, .shift]): tv.undoManager?.redo()
        default: return false
        }
        return true
    }

    static func installMainMenu() { NSApp.mainMenu = mainMenu }

    static let mainMenu: NSMenu = {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        appItem.submenu = appMenu
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "编辑")
        edit.addItem(withTitle: "撤销", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪切", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "复制", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "粘贴", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全选", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        return main
    }()
}

/// 剪贴板窗口里 ↩ 能填进去的 Pounce 窗口（主面板、翻译小窗）。没有目标时照旧粘贴到前台 app
@MainActor
protocol ClipboardTarget: AnyObject {
    var canReceiveClipboard: Bool { get }
    /// 打开剪贴板窗口前：记住光标，失焦也不收起
    func holdForClipboard()
    /// 剪贴板窗口关了。refocus：Esc、↩ 关的，焦点回来；点到别处关的，跟着收起
    func releaseFromClipboard(refocus: Bool)
    func insertFromClipboard(_ text: String)
}
