import AppKit
import ApplicationServices
import Carbon

/// 读前台 app 里选中的文字。先走辅助功能（不碰剪贴板）；读不到再模拟 ⌘C，读完把剪贴板恢复原样。
@MainActor
enum TranslatorSelection {
    static let copyTimeout: TimeInterval = 0.4
    static let pollInterval: UInt64 = 20_000_000   // 20 ms

    static func read() async -> String? {
        if let t = viaAccessibility() { return t }
        let clip = Features.shared.clipboard
        clip.suspend()
        defer { clip.resume() }
        return await viaCopy()
    }

    static func viaAccessibility() -> String? {
        let sys = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return nil }
        // 上面已核对类型
        let el = focused as! AXUIElement
        var sel: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &sel) == .success,
              let text = sel as? String else { return nil }
        return normalized(text)
    }

    static func viaCopy() async -> String? {
        let pb = NSPasteboard.general
        let snap = Paster.Snapshot(pb)
        let before = pb.changeCount
        Paster.postCommand(CGKeyCode(kVK_ANSI_C))
        let deadline = Date().addingTimeInterval(copyTimeout)
        while pb.changeCount == before, Date() < deadline {
            try? await Task.sleep(nanoseconds: pollInterval)
        }
        guard pb.changeCount != before else { return nil }
        let text = pb.string(forType: .string)
        snap.restore(pb)
        return text.flatMap(normalized)
    }

    static func normalized(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
