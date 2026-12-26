import Foundation
import Testing
@testable import PounceCore

/// 藏菜单栏图标：名单怎么算、下沉框怎么排
@Suite struct MenuBarHidingTests {
    typealias H = MenuBarHiding

    @Test func keysRoundTrip() {
        #expect(H.Item(key: "com.tencent.xinWeChat") == .app("com.tencent.xinWeChat"))
        #expect(H.Item(key: "system:6") == .system(6))
        #expect(H.Item.system(6).key == "system:6")
    }

    @Test func allowListDropsHiddenOnly() {
        let a = H.allowedApps(running: ["com.a", "com.b", "com.yie1d.pounce"], hidden: [.app("com.b"), .system(6)], always: ["com.yie1d.pounce"])
        #expect(a.contains("com.a") && !a.contains("com.b") && a.contains("com.yie1d.pounce"))
        #expect(a.contains("com.apple.controlcenter"), "共用的系统进程永远放行，系统图标按编号单独藏")
        let s = H.allowedSystemItems(hidden: [.system(6), .system(2), .app("com.a")])
        #expect(!s.contains(6) && s.contains(2) && s.contains(8) && s.contains(100), "Wi-Fi 藏；时钟、控制中心不能藏")
    }

    @Test func systemIdentifiers() {
        #expect(H.systemID(axIdentifier: "com.apple.menuextra.wifi") == 6)
        #expect(H.systemID(axIdentifier: "com.apple.menuextra.clock") == nil)
    }

    @Test func dropBetweenArrowsHides() {
        let marker = CGRect(x: 100, y: 0, width: 20, height: 24)
        let toggle = CGRect(x: 156, y: 0, width: 20, height: 24)
        let icon = CGRect(x: 120, y: 0, width: 36, height: 24)
        #expect(H.isDropFrame(icon, between: marker, and: toggle))
        #expect(H.isDropFrame(icon, between: toggle, and: marker), "两半左右反过来也行")
        #expect(!H.isDropFrame(CGRect(x: 60, y: 0, width: 36, height: 24), between: marker, and: toggle))
        #expect(!H.isDropFrame(CGRect(x: 180, y: 0, width: 36, height: 24), between: marker, and: toggle))
        #expect(!H.isDropFrame(.zero, between: marker, and: toggle))
    }

    @Test func clockHitAreaAndReplayPoint() {
        let clock = CGRect(x: 1400, y: 4, width: 80, height: 22)
        #expect(H.isClockClick(CGPoint(x: 1394, y: 10), frame: clock), "靠相邻图标一侧多接 6 点")
        #expect(!H.isClockClick(CGPoint(x: 1393, y: 10), frame: clock))
        #expect(H.isClockClick(CGPoint(x: 1504, y: 10), frame: clock), "靠屏幕边缘一侧多接 24 点")
        #expect(!H.isClockClick(CGPoint(x: 1505, y: 10), frame: clock))
        #expect(!H.isClockClick(CGPoint(x: 1450, y: 26), frame: clock), "下边界不重复算进下一行")

        let clicked = CGPoint(x: 1420, y: 12)
        #expect(H.clockReplayPoint(original: clicked, frame: clock) == clicked)
        #expect(H.clockReplayPoint(original: CGPoint(x: 100, y: 100), frame: clock) == CGPoint(x: 1440, y: 15))
    }

    @Test func clockHitAreaSupportsRightToLeftBars() {
        let clock = CGRect(x: 20, y: 4, width: 80, height: 22)
        #expect(H.isClockClick(CGPoint(x: -4, y: 10), frame: clock, isLeftToRight: false))
        #expect(H.isClockClick(CGPoint(x: 106, y: 10), frame: clock, isLeftToRight: false))
        #expect(!H.isClockClick(CGPoint(x: 107, y: 10), frame: clock, isLeftToRight: false))
    }

    @Test func rowsWrap() {
        #expect(H.rows(Array(1...10), perRow: 4) == [[1, 2, 3, 4], [5, 6, 7, 8], [9, 10]])
        #expect(H.rows([Int](), perRow: 4).isEmpty)
        #expect(H.rows([1, 2], perRow: 0) == [[1], [2]], "至少一个一行")
    }
}
