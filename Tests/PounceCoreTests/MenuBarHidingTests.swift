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

    @Test func dropLeftOfDotsHides() {
        let toggle = CGRect(x: 132, y: 0, width: 38, height: 24)
        #expect(H.isDropFrame(CGRect(x: 96, y: 0, width: 36, height: 24), leftOf: toggle))
        #expect(!H.isDropFrame(CGRect(x: 170, y: 0, width: 36, height: 24), leftOf: toggle))
        #expect(!H.isDropFrame(.zero, leftOf: toggle))
    }

    @Test func rowsWrap() {
        #expect(H.rows(Array(1...10), perRow: 4) == [[1, 2, 3, 4], [5, 6, 7, 8], [9, 10]])
        #expect(H.rows([Int](), perRow: 4).isEmpty)
        #expect(H.rows([1, 2], perRow: 0) == [[1], [2]], "至少一个一行")
    }
}
