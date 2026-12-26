import Foundation

/// 藏菜单栏图标的规则（不碰 AppKit，方便测）。
/// macOS 27 只能交一份「哪些能显示」的名单：app 按 bundle id，系统图标按编号。
/// 交互照 Thaw：设置里选要藏的，藏起来的放进开关下面的下沉框，点了临时放回菜单栏打开。
public enum MenuBarHiding {
    /// 名单里的一项：一个 app，或一个系统图标
    public enum Item: Hashable, Sendable {
        case app(String)
        case system(Int)

        /// 存进 UserDefaults 的样子：app 直接是 bundle id，系统图标是 "system:6"
        public var key: String {
            switch self {
            case .app(let b): return b
            case .system(let n): return "system:\(n)"
            }
        }

        public init(key: String) {
            if key.hasPrefix("system:"), let n = Int(key.dropFirst(7)) { self = .system(n) } else { self = .app(key) }
        }
    }

    /// 系统图标：编号和辅助功能里的名字（com.apple.menuextra.xxx），macOS 27.0.1 上核对过。
    /// 时钟（2）和控制中心（8）一直显示，不在这里
    public struct SystemControl: Sendable {
        public let id: Int
        public let axName: String
        public let title: String
    }

    public static let systemControls: [SystemControl] = [
        .init(id: 0, axName: "battery", title: "电池"),
        .init(id: 1, axName: "bluetooth", title: "蓝牙"),
        .init(id: 3, axName: "display", title: "显示器"),
        .init(id: 4, axName: "keyboard-brightness", title: "键盘亮度"),
        .init(id: 5, axName: "sound", title: "声音"),
        .init(id: 6, axName: "wifi", title: "Wi-Fi"),
        .init(id: 7, axName: "screen-mirroring", title: "屏幕镜像"),
    ]

    /// 系统图标的辅助功能 identifier -> 编号；不认识的（时钟、控制中心、别的）是 nil
    public static func systemID(axIdentifier: String) -> Int? {
        systemControls.first { "com.apple.menuextra.\($0.axName)" == axIdentifier }?.id
    }

    /// 几个共用的系统进程：它们的图标只能按编号单独藏，整个进程永远放行
    public static let sharedHosts: Set<String> = ["com.apple.controlcenter", "com.apple.MenuBarAgent", "com.apple.systemuiserver"]

    /// 收起时交给系统的名单：正在运行的 app 去掉要藏的，再加上一直放行的
    public static func allowedApps(running: [String], hidden: Set<Item>, always: Set<String>) -> [String] {
        let hiddenApps = Set(hidden.compactMap { if case .app(let b) = $0 { return b } else { return nil } })
        return Array(Set(running).subtracting(hiddenApps).union(always).union(sharedHosts)).sorted()
    }

    /// 收起时放行的系统图标编号：0...255 去掉要藏的（系统的编号会超过 63，所以给足）
    public static func allowedSystemItems(hidden: Set<Item>) -> [Int] {
        let selectable = Set(systemControls.map(\.id))
        let h = Set(hidden.compactMap { if case .system(let n) = $0, selectable.contains(n) { return n } else { return nil } })
        return (0...255).filter { !h.contains($0) }
    }

    /// 图标松手后，中心是否在两个箭头中间（谁在左边都行）。
    public static func isDropFrame(_ frame: CGRect, between a: CGRect, and b: CGRect) -> Bool {
        frame.width > 0 && frame.midX > min(a.midX, b.midX) && frame.midX < max(a.midX, b.midX)
    }

    /// 系统时钟实际能点的范围比辅助功能报的宽：靠相邻图标一侧 6 点，靠屏幕边缘一侧 24 点。
    public static func isClockClick(_ point: CGPoint, frame: CGRect, isLeftToRight: Bool = true) -> Bool {
        let left = isLeftToRight ? 6.0 : 24.0
        let right = isLeftToRight ? 24.0 : 6.0
        return point.x >= frame.minX - left && point.x <= frame.maxX + right
            && point.y >= frame.minY && point.y < frame.maxY
    }

    /// 重放时只点原来按下的位置；原位置已经不在时钟上才退到时钟中心。
    public static func clockReplayPoint(original: CGPoint, frame: CGRect, isLeftToRight: Bool = true) -> CGPoint {
        isClockClick(original, frame: frame, isLeftToRight: isLeftToRight)
            ? original
            : CGPoint(x: frame.midX, y: frame.midY)
    }

    /// 下沉框排成几行：每行最多 perRow 个
    public static func rows<T>(_ items: [T], perRow: Int) -> [[T]] {
        let n = max(1, perRow)
        return stride(from: 0, to: items.count, by: n).map { Array(items[$0..<min($0 + n, items.count)]) }
    }

    /// 系统图标的 SF Symbol（下沉框里用）
    public static func symbol(systemID: Int) -> String {
        switch systemID {
        case 0: return "battery.75percent"
        case 1: return "wave.3.right"
        case 3: return "sun.max"
        case 4: return "light.max"
        case 5: return "speaker.wave.2"
        case 6: return "wifi"
        case 7: return "rectangle.on.rectangle"
        default: return "circle"
        }
    }
}
