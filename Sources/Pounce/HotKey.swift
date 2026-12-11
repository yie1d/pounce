import AppKit
import Carbon

/// 全局热键：Carbon RegisterEventHotKey，不需要任何权限。
final class HotKeyCenter {
    static let shared = HotKeyCenter()

    private var handlers: [UInt32: () -> Void] = [:]
    private var refs: [UInt32: EventHotKeyRef] = [:]
    private var nextID: UInt32 = 1
    private var installed = false

    struct Combo: Equatable {
        var keyCode: UInt32
        var modifiers: UInt32   // Carbon 修饰键
        var display: String
    }

    /// "cmd+shift+v" → Combo
    static func parse(_ s: String) -> Combo? {
        let parts = s.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let keyName = parts.last else { return nil }
        var mods: UInt32 = 0
        var disp = ""
        for m in parts.dropLast() {
            switch m {
            case "cmd", "command", "⌘": mods |= UInt32(cmdKey); disp += "⌘"
            case "shift", "⇧": mods |= UInt32(shiftKey); disp += "⇧"
            case "alt", "opt", "option", "⌥": mods |= UInt32(optionKey); disp += "⌥"
            case "ctrl", "control", "⌃": mods |= UInt32(controlKey); disp += "⌃"
            default: return nil
            }
        }
        guard let code = keyCodes[keyName] else { return nil }
        return Combo(keyCode: code, modifiers: mods, display: disp + keyName.uppercased().replacingOccurrences(of: "SPACE", with: "Space"))
    }

    static let keyCodes: [String: UInt32] = {
        var m: [String: UInt32] = [
            "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
            "e": 14, "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25,
            "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38,
            "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
            "space": 49, "return": 36, "enter": 36, "tab": 48, "escape": 53, "esc": 53,
        ]
        for (i, c) in [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111].enumerated() { m["f\(i + 1)"] = UInt32(c) }
        return m
    }()

    private func install() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var hk = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &hk)
            let id = hk.id
            DispatchQueue.main.async { HotKeyCenter.shared.handlers[id]?() }
            return noErr
        }, 1, &spec, nil, nil)
    }

    /// 注册一组热键。返回注册失败的那些（被别的程序占了）。
    @discardableResult
    func register(_ combo: String, _ handler: @escaping () -> Void) -> Bool {
        install()
        guard let c = Self.parse(combo) else { return false }
        let id = nextID; nextID += 1
        var ref: EventHotKeyRef?
        let hid = EventHotKeyID(signature: OSType(0x534F_5521), id: id)   // 'SOU!'
        let st = RegisterEventHotKey(c.keyCode, c.modifiers, hid, GetApplicationEventTarget(), 0, &ref)
        guard st == noErr, let ref else { return false }
        refs[id] = ref
        handlers[id] = handler
        return true
    }

    func unregisterAll() {
        for (_, r) in refs { UnregisterEventHotKey(r) }
        refs.removeAll(); handlers.removeAll()
    }
}
