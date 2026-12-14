import AppKit
import Carbon
import ApplicationServices

/// 写剪贴板、粘贴到前台 app。
@MainActor
enum Paster {
    /// nspasteboard.org 约定：剪贴板历史工具看到这两个标记就不记
    static let transient = NSPasteboard.PasteboardType("org.nspasteboard.TransientType")
    static let concealed = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")
    static let source = NSPasteboard.PasteboardType("org.nspasteboard.source")

    static func isTrusted(prompt: Bool) -> Bool {
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": prompt] as CFDictionary)
    }

    /// 复制。secret 为 true 时带隐藏标记，剪贴板历史不记。
    static func copy(_ text: String, secret: Bool) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        pb.setString(Bundle.main.bundleIdentifier ?? "com.yie1d.pounce", forType: source)
        if secret {
            pb.setString("", forType: transient)
            pb.setString("", forType: concealed)
        }
    }

    struct Snapshot {
        let items: [[(NSPasteboard.PasteboardType, Data)]]
        init(_ pb: NSPasteboard) {
            items = (pb.pasteboardItems ?? []).map { it in it.types.compactMap { t in it.data(forType: t).map { (t, $0) } } }
        }
        func restore(_ pb: NSPasteboard) {
            pb.clearContents()
            guard !items.isEmpty else { return }
            pb.writeObjects(items.map { entries in
                let it = NSPasteboardItem()
                for (t, d) in entries { it.setData(d, forType: t) }
                return it
            })
        }
    }

    /// 粘贴文字到前台 app。restore：250 ms 后恢复原剪贴板（条目用；剪贴板历史项不恢复）。
    /// 没有辅助功能权限时只复制，返回 false。
    @discardableResult
    static func paste(_ text: String, secret: Bool, restore: Bool, restoreDelay: Double = 0.25) -> Bool {
        let pb = NSPasteboard.general
        let snap = restore ? Snapshot(pb) : nil
        copy(text, secret: secret)
        guard isTrusted(prompt: false) else { return false }
        let ourCount = pb.changeCount
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            postCommand(CGKeyCode(kVK_ANSI_V))
            if let snap {
                DispatchQueue.main.asyncAfter(deadline: .now() + restoreDelay) {
                    // 期间没人动过剪贴板才恢复
                    if pb.changeCount == ourCount { snap.restore(pb) }
                }
            }
        }
        return true
    }

    /// 发送 ⌘+键。privateState：不带上用户此刻按着的其他修饰键。
    static func postCommand(_ key: CGKeyCode) {
        let src = CGEventSource(stateID: .privateState)
        src?.setLocalEventsFilterDuringSuppressionState([.permitLocalMouseEvents, .permitSystemDefinedEvents],
                                                       state: .eventSuppressionStateSuppressionInterval)
        let down = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: true)
        let up = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cgAnnotatedSessionEventTap)
        up?.post(tap: .cgAnnotatedSessionEventTap)
    }
}

/// 在终端里执行命令。命令作为参数传进脚本，不拼进脚本。
/// reuse：尽量用上次那个标签页（iTerm 记会话 id，系统终端记 tty）；它不在了或正在跑东西，就新开一个，以后复用新的。
/// tab：每次开新标签页（系统终端开不了标签页，开新窗口）；window：每次开新窗口。
enum Terminal {
    static let unsupported = "unsupported"

    enum Mode: String { case reuse, tab, window }

    static let itermScript = #"""
    on isBusy(ttyPath)
      if ttyPath is "" then return false
      set t to do shell script "basename " & quoted form of ttyPath
      set r to do shell script "ps -o stat=,comm= -t " & quoted form of t & " | awk '$1 ~ /\\+/ && $2 !~ /(^|\\/|-)(zsh|bash|sh|fish|login)$/' | head -1"
      return r is not ""
    end isBusy

    on run argv
      set cmd to item 1 of argv
      set mode to item 2 of argv
      set savedId to item 3 of argv
      if application "iTerm" is not running then
        tell application "iTerm"
          activate
          repeat 30 times
            if (count of windows) > 0 then exit repeat
            delay 0.1
          end repeat
          if (count of windows) = 0 then create window with default profile
          set s to current session of current window
          tell s to write text cmd
          return id of s
        end tell
      end if
      tell application "iTerm"
        activate
        if mode is "reuse" and savedId is not "" then
          repeat with w in windows
            repeat with t in tabs of w
              repeat with s in sessions of t
                if (id of s as text) is savedId then
                  if not (my isBusy(tty of s)) then
                    select w
                    select t
                    select s
                    tell s to write text cmd
                    return id of s
                  end if
                end if
              end repeat
            end repeat
          end repeat
        end if
        if mode is "window" or (count of windows) = 0 then
          set w to (create window with default profile)
          set s to current session of w
        else
          tell current window to set t to (create tab with default profile)
          set s to current session of t
        end if
        tell s to write text cmd
        return id of s
      end tell
    end run
    """#

    static let terminalScript = #"""
    on run argv
      set cmd to item 1 of argv
      set mode to item 2 of argv
      set savedId to item 3 of argv
      if application "Terminal" is not running then
        tell application "Terminal"
          activate
          repeat 30 times
            if (count of windows) > 0 then exit repeat
            delay 0.1
          end repeat
          if (count of windows) = 0 then
            set t to do script cmd
          else
            set t to do script cmd in window 1
          end if
          return tty of t
        end tell
      end if
      tell application "Terminal"
        if mode is "reuse" and savedId is not "" then
          repeat with w in windows
            repeat with t in tabs of w
              if (tty of t) is savedId and not (busy of t) then
                do script cmd in t
                set selected of t to true
                set index of w to 1
                activate
                return tty of t
              end if
            end repeat
          end repeat
        end if
        set t to do script cmd
        activate
        return tty of t
      end tell
    end run
    """#

    static func savedKey(_ bundleID: String) -> String { "terminal.reuse." + bundleID }

    /// 后台执行，5 秒超时。返回错误信息（不支持的终端返回 unsupported）。
    static func run(_ command: String, app: URL, mode: Mode, completion: @escaping @MainActor (String?) -> Void) {
        let id = Bundle(url: app)?.bundleIdentifier ?? ""
        let script: String
        switch id {
        case "com.googlecode.iterm2": script = itermScript
        case "com.apple.Terminal": script = terminalScript
        default:
            DispatchQueue.main.async { completion(unsupported) }
            return
        }
        let saved = UserDefaults.standard.string(forKey: savedKey(id)) ?? ""
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-", command, mode.rawValue, saved]
            let inPipe = Pipe(), errPipe = Pipe(), outPipe = Pipe()
            p.standardInput = inPipe
            p.standardError = errPipe
            p.standardOutput = outPipe
            var err: String?
            var outData = Data()
            let reader = DispatchQueue(label: "pounce.terminal.out")
            do {
                try p.run()
                reader.async { outData = outPipe.fileHandleForReading.readDataToEndOfFile() }
                inPipe.fileHandleForWriting.write(script.data(using: .utf8)!)
                try? inPipe.fileHandleForWriting.close()
                let deadline = Date().addingTimeInterval(5)
                while p.isRunning && Date() < deadline { usleep(20_000) }
                if p.isRunning { p.terminate(); err = "终端没响应（5 秒）" }
                else if p.terminationStatus != 0 {
                    let e = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    err = e.trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    reader.sync {}
                    // 记下这次用的标签页，下次复用
                    let used = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !used.isEmpty { UserDefaults.standard.set(used, forKey: savedKey(id)) }
                }
            } catch { err = "\(error)" }
            DispatchQueue.main.async { completion(err) }
        }
    }

    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
}
