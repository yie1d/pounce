import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PounceCore

// 设置页：选 app 的下拉菜单（照 Alfred：带图标，只列本机装了的，最后一项「选择其他 app…」）、图标、网站图标

@MainActor
enum Icons {
    private static var cache: [String: NSImage] = [:]

    /// app 或文件的图标，16pt
    static func file(_ path: String) -> NSImage {
        let p = Paths.expand(path)
        if let i = cache[p] { return i }
        let i = (NSWorkspace.shared.icon(forFile: p).copy() as? NSImage) ?? NSImage()
        i.size = NSSize(width: 16, height: 16)
        cache[p] = i
        return i
    }

    static func symbol(_ name: String) -> NSImage {
        NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage()
    }

    /// 配置里的 app（路径 / bundle id / 名字）→ 图标；找不到用问号
    static func app(_ ref: String) -> NSImage {
        guard let u = ActionRunner.findApp(ref) else { return symbol("questionmark.app") }
        return file(u.path)
    }
}

/// 下拉菜单里列哪些 app
@MainActor
enum AppCandidates {
    static let terminalIDs = ["com.googlecode.iterm2", "com.apple.Terminal", "dev.warp.Warp-Stable", "com.mitchellh.ghostty",
                              "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm", "co.zeit.hyper", "org.tabby"]

    /// 只认装在这几个地方的，排除 Downloads 里的旧副本、别的磁盘上的
    static let roots = ["/Applications/", "/System/Applications/", Paths.home + "/Applications/"]

    static func installed(_ ids: [String]) -> [URL] {
        ids.compactMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }
    }

    static var terminals: [URL] { unique(installed(terminalIDs)) }

    static func sorted(_ urls: [URL]) -> [URL] {
        urls.sorted { SettingsUI.appName(path: $0.path).localizedStandardCompare(SettingsUI.appName(path: $1.path)) == .orderedAscending }
    }

    static func unique(_ urls: [URL]) -> [URL] {
        var seen = Set<String>(), out: [URL] = []
        for u in urls where roots.contains(where: { u.path.hasPrefix($0) }) && !u.path.contains("/.") {   // 跳过 .xxx.app.installing 这类安装中的临时 app
            let key = Bundle(url: u)?.bundleIdentifier ?? u.path
            if seen.insert(key).inserted { out.append(u) }
        }
        return out
    }
}

/// 选 app 的下拉菜单。选中后 commit 的是 app 路径（~ 缩写）；value 也认旧写法的 app 名、bundle id。
struct AppPopup: NSViewRepresentable {
    let value: String
    let candidates: () -> [URL]
    let commit: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.target = context.coordinator
        b.action = #selector(Coordinator.picked(_:))
        b.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        context.coordinator.parent = self
        context.coordinator.rebuild(b)
    }

    static let other = "\u{1}other"

    @MainActor
    final class Coordinator: NSObject {
        var parent: AppPopup
        private var builtFor: String?
        init(_ p: AppPopup) { parent = p }

        func rebuild(_ b: NSPopUpButton) {
            guard builtFor != parent.value else { return }
            builtFor = parent.value
            let menu = NSMenu()
            let current = ActionRunner.findApp(parent.value)?.standardizedFileURL
            var list = parent.candidates().map(\.standardizedFileURL)
            if let current, !list.contains(current) { list.insert(current, at: 0) }
            var selected: NSMenuItem?
            if current == nil, !parent.value.isEmpty {
                let it = NSMenuItem(title: "\(AppRef.displayName(parent.value))（没找到）", action: nil, keyEquivalent: "")
                it.image = Icons.symbol("questionmark.app")
                menu.addItem(it)
                menu.addItem(.separator())
                selected = it
            }
            for u in list {
                let it = NSMenuItem(title: SettingsUI.appName(path: u.path), action: nil, keyEquivalent: "")
                it.image = Icons.file(u.path)
                it.representedObject = u.path
                it.toolTip = Paths.shorten(u.path)
                menu.addItem(it)
                if u == current { selected = it }
            }
            menu.addItem(.separator())
            let o = NSMenuItem(title: "选择其他 app…", action: nil, keyEquivalent: "")
            o.representedObject = AppPopup.other
            menu.addItem(o)
            b.menu = menu
            if let selected { b.select(selected) }
        }

        @objc func picked(_ b: NSPopUpButton) {
            let rep = b.selectedItem?.representedObject as? String
            var path = rep
            if rep == AppPopup.other { path = SettingsUI.chooseApp()?.path }
            guard let path else { builtFor = nil; rebuild(b); return }
            let v = Paths.shorten(path)
            builtFor = nil
            if v != parent.value { parent.commit(v) } else { rebuild(b) }
        }
    }
}

/// 搜索引擎的网站图标：取 https://域名/favicon.ico（取不到再试上一级域名），只存在内存里；取不到用地球图标。
@MainActor
final class Favicons: ObservableObject {
    static let shared = Favicons()
    /// 有新图标到了就加一，列表据此刷新
    @Published private(set) var version = 0
    private var images: [String: NSImage] = [:]
    private var loading: Set<String> = []
    static let fallback = Icons.symbol("globe")

    static func host(_ template: String) -> String? {
        guard let h = URL(string: template.replacingOccurrences(of: "{query}", with: "x"))?.host?.lowercased(), !h.isEmpty else { return nil }
        return h
    }

    func icon(_ template: String) -> NSImage {
        guard let host = Self.host(template) else { return Self.fallback }
        if let i = images[host] { return i }
        load(host)
        return Self.fallback
    }

    private func load(_ host: String) {
        guard loading.insert(host).inserted else { return }
        var hosts = [host]
        let parts = host.split(separator: ".")
        if parts.count > 2 { hosts.append(parts.dropFirst().joined(separator: ".")) }
        Task {
            for h in hosts {
                if let d = await Self.fetch(h), let img = NSImage(data: d), img.isValid, img.size.width > 0 {
                    img.size = NSSize(width: 16, height: 16)
                    images[host] = img
                    version += 1
                    return
                }
            }
            images[host] = Self.fallback   // 取不到也记下，这次运行不再重试
        }
    }

    nonisolated static func fetch(_ host: String) async -> Data? {
        guard let u = URL(string: "https://\(host)/favicon.ico") else { return nil }
        let req = URLRequest(url: u, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 6)
        guard let (d, r) = try? await URLSession.shared.data(for: req),
              (r as? HTTPURLResponse)?.statusCode == 200, !d.isEmpty else { return nil }
        return d
    }
}

extension SettingsUI {
    /// 在设置窗口上弹一个编辑小窗（sheet）。content 拿到 close，点保存 / 取消时调用。
    @MainActor static func sheet<V: View>(_ content: (_ close: @escaping () -> Void) -> V) {
        guard let parent = Features.shared.settings.window else { return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let close: () -> Void = { [weak w, weak parent] in if let w { parent?.endSheet(w) } }
        let host = NSHostingController(rootView: content(close).padding(20).frame(width: 460))
        host.sizingOptions = .preferredContentSize
        w.contentViewController = host
        parent.beginSheet(w)
    }
}
