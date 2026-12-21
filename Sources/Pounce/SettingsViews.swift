import AppKit
import SwiftUI
import ServiceManagement
import Carbon
import PounceCore

/// 设置窗口：左边分组列表，右边是这一项的设置
struct SettingsRoot: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        NavigationSplitView {
            List(selection: Binding(get: { model.page }, set: { PendingEdits.flush(); model.page = $0 })) {
                row(.general)
                Section("功能") { ForEach(SettingsModel.Page.features) { row($0) } }
                    .collapsible(false)      // 侧栏的分组默认能折叠，这里只是个分组标题
                row(.appearance)
                row(.advanced)
                row(.about)
            }
            .navigationSplitViewColumnWidth(min: 150, ideal: 170, max: 220)
            .toolbar(removing: .sidebarToggle)
        } detail: {
            VStack(spacing: 0) {
                if let err = model.error {
                    Label(err, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.white).font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8).background(.red.opacity(0.85))
                }
                page(model.page ?? .general)
                    .formStyle(.grouped)
            }
            .navigationTitle((model.page ?? .general).title)
            // 顶上那条不要单独的底色和下面那根线：和下面的内容连成一片（和系统设置一样），左边的分隔线也就对得齐了
            .toolbarBackground(.hidden, for: .windowToolbar)
        }
        .frame(minWidth: 680, minHeight: 420)
    }

    func row(_ p: SettingsModel.Page) -> some View {
        Label(p.title, systemImage: p.symbol).tag(p)
    }

    @ViewBuilder func page(_ p: SettingsModel.Page) -> some View {
        switch p {
        case .general: GeneralPage(model: model)
        case .apps: AppsPage(model: model)
        case .files: FilesPage(model: model)
        case .entries: EntriesPage(model: model)
        case .web: WebPage(model: model)
        case .shell: ShellPage(model: model)
        case .clipboard: ClipboardPage(model: model)
        case .translate: TranslatePage(model: model)
        case .screenshot: ScreenshotPage(model: model)
        case .appearance: AppearancePage(model: model)
        case .advanced: AdvancedPage(model: model)
        case .about: AboutPage(update: Features.shared.update.model)
        }
    }
}

// MARK: 通用

struct GeneralPage: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var st = FieldState()   // problem: 开机自启的错误；tick: 刷新权限状态

    var body: some View {
        Form {
            Section {
                LabeledContent("打开 Pounce") { HotKeyField(value: model.config.hotkey) { s in model.update { $0.hotkey = s } } }
                Toggle("开机自动启动", isOn: Binding(get: { SMAppService.mainApp.status == .enabled }, set: setLogin))
                if let e = st.problem { Text(e).font(.caption).foregroundStyle(.red) }
            }
            Section {
                Toggle("计算器", isOn: model.enabled("calc"))
                Text("不用开头词，直接打算式：3*1024、0xff+1、50% of 380、sqrt(2)、2^10。↩ 或 ⌘C 复制结果。").font(.caption).foregroundStyle(.secondary)
                Toggle("端口和进程", isOn: model.enabled("process"))
                Text("port 1420 看谁占着端口，只打 port 列出所有在监听的；kill chrome 按名字找进程。↩ 或 ⌘⌫ 结束，⌘O 里能强制结束。").font(.caption).foregroundStyle(.secondary)
            } header: { Text("小工具") }
            Section("权限") {
                let _ = st.tick
                PermissionRow(title: "辅助功能", detail: "粘贴、读选中文字要用", granted: AXIsProcessTrusted(), anchor: "Privacy_Accessibility")
                FullDiskRow(granted: Permissions.fullDiskAccess)
                ScreenCaptureRow(granted: CGPreflightScreenCaptureAccess())
                AutomationRow(terminal: model.config.effectiveTerminal, tick: st.tick)
            }
        }
        // 从系统设置开完权限回来时刷新
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in st.tick += 1 }
    }

    func setLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            st.problem = nil
        } catch {
            st.problem = "没设上：\(error.localizedDescription)"
        }
        st.tick += 1
    }
}

struct PermissionRow: View {
    let title: String
    let detail: String
    let granted: Bool?   // nil = 查不了
    let anchor: String

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: granted == true ? "checkmark.circle.fill" : granted == false ? "xmark.circle.fill" : "questionmark.circle")
                .foregroundStyle(granted == true ? .green : granted == false ? .red : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(granted == true ? "打开系统设置" : "去开启") { SettingsUI.openSystemSettings(anchor) }
        }
    }
}

/// 屏幕录制：截图要用。第一次请求时系统会弹窗并把 Pounce 加进列表；开完要重启才生效
struct ScreenCaptureRow: View {
    let granted: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: granted ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(granted ? .green : .red)
            VStack(alignment: .leading, spacing: 2) {
                Text("屏幕录制")
                Text(granted ? "截图要用" : "截图要用。「去开启」后在系统设置里打开 Pounce，再点「重启 Pounce」。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                Button("打开系统设置") { SettingsUI.openSystemSettings("Privacy_ScreenCapture") }
            } else {
                Button("去开启") {
                    if !CGRequestScreenCaptureAccess() { SettingsUI.openSystemSettings("Privacy_ScreenCapture") }
                }
                Button("重启 Pounce") { Permissions.relaunch() }
            }
        }
    }
}

/// 完全磁盘访问：这个权限不会自动把 app 加进列表，要自己拖进去；开完要重启才生效
struct FullDiskRow: View {
    let granted: Bool?

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: granted == true ? "checkmark.circle.fill" : granted == false ? "xmark.circle.fill" : "questionmark.circle")
                .foregroundStyle(granted == true ? .green : granted == false ? .red : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("完全磁盘访问")
                Text(granted == true ? "索引 ~ 下受保护的文件夹（桌面、文稿、下载等）要用"
                     : "「去开启」会打开系统设置，并在访达里选中 Pounce：把它拖进列表、打开开关，再点「重启 Pounce」才生效。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted == true {
                Button("打开系统设置") { SettingsUI.openSystemSettings("Privacy_AllFiles") }
            } else {
                Button("去开启") {
                    SettingsUI.openSystemSettings("Privacy_AllFiles")
                    NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
                }
                Button("重启 Pounce") { Permissions.relaunch() }
            }
        }
    }
}

/// 不用 @State：命令行工具链没有 SwiftUI 宏插件
final class AutomationModel: ObservableObject {
    @Published var state: Permissions.Automation = .unknown
    @Published var asking = false
    var checking = false   // 查询可能卡住（目标 app 没响应），同一时间只查一次
}

/// 自动化：macOS 要等 app 第一次控制别的 app 时才把它列出来。这里直接向终端请求，系统马上弹窗问
struct AutomationRow: View {
    let terminal: String
    let tick: Int
    @StateObject private var m = AutomationModel()
    var state: Permissions.Automation { m.state }

    var name: String { AppRef.displayName(terminal) }
    var bundleID: String? { ActionRunner.findApp(terminal).flatMap { Bundle(url: $0)?.bundleIdentifier } }

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            Image(systemName: state == .granted ? "checkmark.circle.fill" : state == .denied ? "xmark.circle.fill" : "questionmark.circle")
                .foregroundStyle(state == .granted ? .green : state == .denied ? .red : .secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("自动化（控制 \(name)）")
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            switch state {
            case .granted, .denied:
                Button("打开系统设置") { SettingsUI.openSystemSettings("Privacy_Automation") }
            default:
                Button(m.asking ? "等你在弹窗里选…" : "请求权限") { request() }.disabled(m.asking || bundleID == nil)
            }
        }
        .onAppear { refresh() }
        .onChange(of: tick) { refresh() }
        .onChange(of: terminal) { refresh() }
    }

    var detail: String {
        switch state {
        case .granted: return "> 命令、⌥↩ 在终端打开要用。已允许。"
        case .denied: return "已拒绝。去系统设置 → 自动化，在 Pounce 下面打开 \(name)。"
        case .unsupported: return "\(name) 不能被自动控制，命令会复制好再打开它。"
        default: return "> 命令、⌥↩ 在终端打开要用。点「请求权限」，系统会弹窗问你，点「好」。"
        }
    }

    func refresh() {
        guard let id = bundleID else { m.state = .unknown; return }
        let m = self.m
        guard !m.checking else { return }
        m.checking = true
        DispatchQueue.global(qos: .userInitiated).async {
            let s = Permissions.automation(bundleID: id, ask: false)
            DispatchQueue.main.async { m.state = s; m.checking = false }
        }
    }

    func request() {
        guard let id = bundleID, let url = ActionRunner.findApp(terminal) else { return }
        let m = self.m
        m.asking = true
        // 终端没开时问不了（系统要目标 app 在运行），先在后台打开它
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false
        cfg.hides = true
        NSWorkspace.shared.openApplication(at: url, configuration: cfg) { _, _ in
            DispatchQueue.global(qos: .userInitiated).async {
                var s = Permissions.Automation.notRunning
                for _ in 0..<50 {
                    s = Permissions.automation(bundleID: id, ask: true)   // 会一直等到用户在弹窗里选完
                    if s != .notRunning { break }
                    usleep(100_000)
                }
                DispatchQueue.main.async { m.state = s; m.asking = false }
            }
        }
    }
}

enum Permissions {
    enum Automation: Equatable { case granted, denied, notAsked, notRunning, unsupported, unknown }

    /// 能不能控制某个 app。ask = true 时没问过会弹窗，并且一直等到用户选完（别在主线程调）
    static func automation(bundleID: String, ask: Bool) -> Automation {
        if bundleID != "com.googlecode.iterm2" && bundleID != "com.apple.Terminal" { return .unsupported }
        var desc = AEAddressDesc()
        let bytes = Array(bundleID.utf8)
        let made = bytes.withUnsafeBufferPointer { AECreateDesc(typeApplicationBundleID, $0.baseAddress, $0.count, &desc) }
        guard made == noErr else { return .unknown }
        defer { AEDisposeDesc(&desc) }
        switch AEDeterminePermissionToAutomateTarget(&desc, typeWildCard, typeWildCard, ask) {
        case noErr: return .granted
        case OSStatus(errAEEventNotPermitted): return .denied
        case OSStatus(errAEEventWouldRequireUserConsent): return .notAsked
        case OSStatus(procNotFound): return .notRunning
        default: return .unknown
        }
    }

    /// 退出再打开自己（完全磁盘访问要重启才生效）
    static func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    /// 试几个只有完全磁盘访问才能读的文件：有一个能打开就是开了；都打不开且有 EPERM / EACCES 就是没开；文件都不在就不知道。
    /// macOS 27 上用户目录下已经没有 TCC.db，所以不能只靠它。
    static var fullDiskAccess: Bool? {
        let probes = ["/Library/Application Support/com.apple.TCC/TCC.db",
                      Paths.home + "/Library/Application Support/com.apple.TCC/TCC.db",
                      Paths.home + "/Library/Safari/Bookmarks.plist",
                      Paths.home + "/Library/Messages/chat.db"]
        var denied = false
        for p in probes {
            let fd = open(p, O_RDONLY)
            if fd >= 0 { close(fd); return true }
            if errno == EPERM || errno == EACCES { denied = true }
        }
        return denied ? false : nil
    }
}

// MARK: 外观

struct AppearancePage: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var st = FieldState()   // number: 拖动中的宽度

    var body: some View {
        Form {
            Section {
                LabeledContent("面板宽度") {
                    HStack {
                        Slider(value: Binding(get: { st.number ?? model.config.panelWidth }, set: { st.number = $0 }), in: 480...1400, step: 10) { editing in
                            if !editing, let w = st.number { model.update { $0.panelWidth = w }; st.number = nil }
                        }
                        .frame(width: 220)
                        Text("\(Int(st.number ?? model.config.panelWidth))").monospacedDigit().frame(width: 44, alignment: .trailing)
                    }
                }
                Stepper("显示几行：\(model.config.visibleRows)", value: model.binding(\.visibleRows), in: 4...20)
                LabeledContent("浅色 / 深色") { Text("跟随系统").foregroundStyle(.secondary) }
                LabeledContent("面板位置") {
                    HStack {
                        Button("回到默认位置") { PanelController.resetSavedPositions(); st.note = "已重置，下次弹出时生效" }
                        if let n = st.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                    }
                }
            }
        }
    }
}

// MARK: 高级

struct AdvancedPage: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var st = FieldState()

    static let order: [ActionKind] = [.primary, .reveal, .iterm, .copy, .parent, .enter, .preview, .delete, .copyName]
    static let names: [ActionKind: String] = [
        .primary: "用它（打开 / 粘贴 / 执行）", .reveal: "看它在哪", .iterm: "在终端打开", .copy: "复制",
        .parent: "上一级", .enter: "进去", .preview: "预览", .delete: "删除", .copyName: "复制名字",
    ]
    static let others: [(String, String)] = [
        ("⌘O", "操作列表"), ("↑ ↓ / ⌃P ⌃N", "上下移动"), ("⌘1~⌘9", "执行第 n 项"), ("Tab", "把名字或路径填进输入框"),
        ("Esc", "清空 / 返回 / 关闭"), ("⌫（输入为空）", "回上一层"), ("⇧⌘.", "显示 / 隐藏隐藏文件"),
        ("⌘Z", "撤销刚才的删除"), ("⌥⌘A", "起别名"), ("⌘,", "设置"),
    ]

    var body: some View {
        Form {
            Section("按键（现在只能看，不能在这里改）") {
                let rows = Self.order.map { (Actions.shortcuts[$0] ?? "", Self.names[$0] ?? $0.rawValue) } + Self.others
                ListBox(count: rows.count, columns: [ListColumn(title: "做什么", width: 260), ListColumn(title: "按键", mono: true)], rows: 7.5,
                        cell: { i, col in col == 0 ? ListCell(text: rows[i].1) : ListCell(text: rows[i].0, dim: true) },
                        add: nil, remove: nil)
            }
            Section {
                HStack {
                    Button("打开配置文件夹") { Paths.ensure(Paths.configDir); NSWorkspace.shared.open(URL(fileURLWithPath: Paths.configDir)) }
                    Button("打开日志") { Paths.ensure(Paths.logDir); NSWorkspace.shared.open(URL(fileURLWithPath: Paths.logDir)) }
                }
                HStack {
                    Button("重置学习记录…", role: .destructive, action: resetLearning)
                    if let n = st.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                }
            } footer: {
                Text("学习记录让常选的排在前面。重置后排名回到初始状态。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    func resetLearning() {
        guard SettingsUI.confirm("重置全部学习记录？", info: "常用项的排名会回到初始状态，不能撤销。", ok: "重置") else { return }
        if let engine = Features.shared.engine {
            engine.learner.resetAll()
            st.note = "已重置"
        } else {
            st.note = "Pounce 还没启动完，没重置"
        }
    }
}
