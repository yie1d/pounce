import AppKit

// 只允许一个 Pounce 在跑
let bundleID = Bundle.main.bundleIdentifier ?? "com.yie1d.pounce"
let others = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { $0 != .current }
if !others.isEmpty, Bundle.main.bundleIdentifier != nil {
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = MainActor.assumeIsolated { AppDelegate() }
app.delegate = delegate
app.run()
