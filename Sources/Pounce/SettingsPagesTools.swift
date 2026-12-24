import AppKit
import SwiftUI
import PounceCore

// 设置页：网页搜索、终端、剪贴板、翻译

struct WebPage: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var icons = Favicons.shared   // 网站图标到了刷新列表

    var body: some View {
        let web = model.config.web
        let _ = icons.version
        Form {
            Section { Toggle("启用", isOn: model.enabled("web")) }
            Section {
                ListBox(count: web.count,
                        columns: [ListColumn(title: "名字", width: 170), ListColumn(title: "关键词", width: 80, mono: true), ListColumn(title: "网址")],
                        cell: { i, col in
                            let e = web[i]
                            switch col {
                            case 0: return ListCell(text: e.name, icon: icons.icon(e.template))
                            case 1: return ListCell(text: e.prefix)
                            default: return ListCell(text: e.template, dim: true)
                            }
                        },
                        open: { i in edit(i) },
                        add: { edit(nil) },
                        remove: { i in model.update { if $0.web.indices.contains(i) { $0.web.remove(at: i) } } })
            } header: {
                Text("搜索引擎")
            } footer: {
                Text("在面板里打「关键词 空格 要搜的字」。点 + 添加，双击一行修改。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// i 为 nil 是新加
    func edit(_ i: Int?) {
        let web = model.config.web
        let engine = i.flatMap { web.indices.contains($0) ? web[$0] : nil }
        let others = web.enumerated().filter { $0.offset != i }.map(\.element)
        SettingsUI.sheet { close in
            WebEngineSheet(engine: engine, others: others, save: { e in
                model.update { c in
                    if let i {
                        guard c.web.indices.contains(i) else { return }
                        let old = c.web[i].prefix
                        c.web[i] = e
                        // 改了关键词，「没搜到时」里用它的命令也跟着改
                        if old != e.prefix {
                            c.fallbacks = c.fallbacks.map { f in
                                var f = f
                                if f.run.hasPrefix(old + " ") { f.run = e.prefix + f.run.dropFirst(old.count) }
                                return f
                            }
                        }
                    } else {
                        c.web.append(e)
                    }
                }
            }, close: close)
        }
    }

}

struct ShellPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("shell"))
                LabeledContent("开头词") {
                    CommitField(title: "", value: model.config.shellPrefix, width: 80, validate: CommitField.prefixRule) { s in model.update { $0.shellPrefix = s } }
                }
                LabeledContent("终端 app") {
                    AppPopup(value: model.config.effectiveTerminal, candidates: { AppCandidates.terminals }) { v in model.update { $0.terminal = v } }.fixedSize()
                }
                Picker("在哪执行", selection: Binding(
                    get: { model.config.shellReuse ? 0 : (model.config.shellNewTab ? 1 : 2) },
                    set: { v in model.update { $0.shellReuse = v == 0; if v > 0 { $0.shellNewTab = v == 1 } } })) {
                    Text("尽量用同一个标签页（正在跑东西或找不到时新开）").tag(0)
                    Text("每次开新标签页").tag(1)
                    Text("每次开新窗口").tag(2)
                }
                .pickerStyle(.radioGroup)
            } footer: {
                Text("例：> git status。↩ 在终端执行；⌥↩ 换一种方式开终端；⌘↩ 后台执行，不开终端，也不提示结果；想看输出或错误，就用 ↩ 在终端跑。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

struct ClipboardPage: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var st = FieldState()   // note: 清空后的提示

    var body: some View {
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("clipboard"))
                LabeledContent("打开剪贴板") { HotKeyField(value: model.config.clipboardHotkey) { s in model.update { $0.clipboardHotkey = s } } }
                LabeledContent("最多存几条") {
                    CommitField(title: "", value: "\(model.config.clipboardMaxItems)", width: 80, validate: { s in
                        guard let n = Int(s), (10...100_000).contains(n) else { return "10 到 100000" }
                        return nil
                    }) { s in if let n = Int(s) { model.update { $0.clipboardMaxItems = n } } }
                }
            }
            Section {
                let ids = model.config.clipboardExcludeApps
                ListBox(count: ids.count, columns: [ListColumn(title: "app", width: 200), ListColumn(title: "标识")],
                        cell: { i, col in
                            let id = ids[i]
                            let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
                            if col == 1 { return ListCell(text: id, dim: true) }
                            return ListCell(text: u.map { SettingsUI.appName(path: $0.path) } ?? "（没装）", icon: u.map { Icons.file($0.path) } ?? Icons.symbol("questionmark.app"))
                        },
                        open: { i in editApp(i) },
                        add: { editApp(nil) },
                        remove: { i in model.update { if $0.clipboardExcludeApps.indices.contains(i) { $0.clipboardExcludeApps.remove(at: i) } } })
            } header: {
                Text("不记这些 app 里复制的")
            } footer: {
                Text("双击一行换成别的 app。").font(.caption).foregroundStyle(.secondary)
            }
            Section {
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    LabeledContent("现在存了") { Text("\(Features.shared.clipboard.count) 条").foregroundStyle(.secondary) }
                }
                HStack {
                    Button(Features.shared.clipboard.isPaused ? "恢复记录" : "暂停记录") { _ = Features.shared.clipboard.togglePause(); st.tick += 1 }
                        .id(st.tick)
                    Button("清空历史…", role: .destructive) {
                        guard SettingsUI.confirm("清空全部剪贴板历史？", info: "连同图片一起删掉，不能撤销。", ok: "清空") else { return }
                        Features.shared.clipboard.clearAll()
                        st.note = "已清空"
                    }
                    if let n = st.note { Text(n).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }

    /// i 为 nil 是新加。配置里存 bundle id
    func editApp(_ i: Int?) {
        let ids = model.config.clipboardExcludeApps
        let current = i.flatMap { ids.indices.contains($0) ? ids[$0] : nil }
        let path = current.flatMap { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) }.map { Paths.shorten($0.path) }
        let others = Set(ids.enumerated().filter { $0.offset != i }.map(\.element))
        func bundleID(_ p: String) -> String? { Bundle(path: Paths.expand(p))?.bundleIdentifier }
        SettingsUI.sheet { close in
            AppSheet(title: i == nil ? "添加不记的 app" : "修改不记的 app", path: path, validate: { p in
                guard let id = bundleID(p) else { return "读不到这个 app 的标识" }
                return others.contains(id) ? "已经在列表里了" : nil
            }, save: { p in
                guard let id = bundleID(p) else { return }
                model.update { c in
                    if let i { if c.clipboardExcludeApps.indices.contains(i) { c.clipboardExcludeApps[i] = id } }
                    else { c.clipboardExcludeApps.append(id) }
                }
            }, close: close)
        }
    }
}

struct TranslatePage: View {
    @ObservedObject var model: SettingsModel
    @StateObject private var st = TranslateState()
    @FocusState private var keyFocused: Bool

    static let languages: [(String, String)] = [
        ("zh-Hans", "简体中文"), ("zh-Hant", "繁體中文"), ("en", "English"), ("ja", "日本語"), ("ko", "한국어"),
        ("fr", "Français"), ("de", "Deutsch"), ("es", "Español"), ("ru", "Русский"),
    ]

    var preset: (id: String, name: String, baseURL: String, model: String, needsKey: Bool)? {
        TranslateFeature.presets.first { $0.id == model.config.translateProvider }
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("translate"))
                LabeledContent("翻译选中文字") { HotKeyField(value: model.config.translateSelectionHotkey) { s in model.update { $0.translateSelectionHotkey = s } } }
                LabeledContent("打开翻译小窗") { HotKeyField(value: model.config.translateWindowHotkey) { s in model.update { $0.translateWindowHotkey = s } } }
                Picker("译成", selection: model.binding(\.translateTarget)) {
                    ForEach(Self.languages, id: \.0) { Text($0.1).tag($0.0) }
                    if !Self.languages.contains(where: { $0.0 == model.config.translateTarget }) {
                        Text(model.config.translateTarget).tag(model.config.translateTarget)
                    }
                }
            } footer: {
                Text("原文已经是这种语言时翻成英文。").font(.caption).foregroundStyle(.secondary)
            }
            Section("服务商") {
                Picker("服务商", selection: Binding(get: { model.config.translateProvider }, set: choose)) {
                    ForEach(TranslateFeature.presets, id: \.id) { Text($0.name).tag($0.id) }
                    if !TranslateFeature.presets.contains(where: { $0.id == "custom" }) { Text("自定义").tag("custom") }
                    if model.config.translateProvider != "custom" && preset == nil {
                        Text(model.config.translateProvider).tag(model.config.translateProvider)
                    }
                }
                LabeledContent("地址") {
                    CommitField(title: "", value: model.config.translateBaseURL, prompt: preset?.baseURL ?? "https://…/v1", width: 320) { s in model.update { $0.translateBaseURL = s } }
                }
                LabeledContent("模型") {
                    CommitField(title: "", value: model.config.translateModel, prompt: preset?.model, width: 320) { s in model.update { $0.translateModel = s } }
                }
                LabeledContent("API Key") {
                    VStack(alignment: .trailing, spacing: 2) {
                        SecureField("", text: $st.apiKey, prompt: Text(preset?.needsKey == false ? "不需要" : "存在钥匙串里"))
                            .textFieldStyle(.roundedBorder).labelsHidden()
                            .frame(width: 320)
                            .onChange(of: st.apiKey) { _, _ in if keyFocused { PendingEdits.set(st) { saveKey() } } }
                            .multilineTextAlignment(.leading)
                            .focused($keyFocused)
                            .onSubmit(saveKey)
                            .onChange(of: keyFocused) { _, f in if !f { saveKey() } }
                        if let v = st.keyNote { Text(v).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                HStack {
                    Button(st.testing ? "测试中…" : "测试连接", action: test).disabled(st.testing)
                    if let r = st.testResult {
                        Label(r.text, systemImage: r.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                            .foregroundStyle(r.ok ? .green : .red).font(.callout)
                    }
                }
            }
            Section {
                HStack {
                    Button("清空翻译记录…", role: .destructive) {
                        guard SettingsUI.confirm("清空全部翻译记录？", info: "不能撤销。", ok: "清空") else { return }
                        Features.shared.translate.clearHistory()
                        st.historyNote = "已清空"
                    }
                    if let v = st.historyNote { Text(v).font(.caption).foregroundStyle(.secondary) }
                }
            }
        }
    }

    func choose(_ id: String) {
        guard id != model.config.translateProvider else { return }
        let p = TranslateFeature.presets.first { $0.id == id }
        model.update { c in
            c.translateProvider = id
            // 换到预设时填上它的默认地址和模型；自定义保留原来填的
            if let p, id != "custom" { c.translateBaseURL = p.baseURL; c.translateModel = p.model }
        }
        st.testResult = nil
    }

    func saveKey() {
        let k = st.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard k != (Keychain.get("translate.apiKey") ?? "") else { return }
        st.keyNote = Keychain.set(k.isEmpty ? nil : k, account: "translate.apiKey") ? (k.isEmpty ? "已删除" : "已存进钥匙串") : "存钥匙串失败"
    }

    func test() {
        PendingEdits.flush()   // 地址、模型、Key 里正在打的字先存上
        saveKey()
        st.testing = true
        st.testResult = nil
        let key = st.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        Features.shared.translate.testConnection(config: model.config, apiKey: key.isEmpty ? nil : key) { err in
            st.testing = false
            st.testResult = err.map { (false, $0) } ?? (true, "通了")
        }
    }
}

final class TranslateState: ObservableObject {
    @Published var apiKey = Keychain.get("translate.apiKey") ?? ""
    @Published var keyNote: String?
    @Published var testing = false
    @Published var testResult: (ok: Bool, text: String)?
    @Published var historyNote: String?
}

struct ScreenshotPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("screenshot"))
                LabeledContent("截图") { HotKeyField(value: model.config.screenshotHotkey) { s in model.update { $0.screenshotHotkey = s } } }
                LabeledContent("默认保存到") {
                    HStack(spacing: 8) {
                        Text(model.config.screenshotSaveDir).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("选择…") {
                            if let d = SettingsUI.chooseFolder(startingAt: model.config.screenshotSaveDir) { model.update { $0.screenshotSaveDir = d } }
                        }
                    }
                }
            } footer: {
                Text("按热键后：拖一块，或单击框住鼠标下的窗口。框完自动复制，原地出预览卡片，能编辑、保存、识字、翻译、钉在屏幕上。保存时弹出选位置的窗口，从这里的文件夹开始。要「屏幕录制」权限，见 通用 → 权限。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// 小工具：一个开关一行，问号上停一下看说明
struct ToolsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                row("计算器", "calc", "不用开头词，直接在面板里打算式：3*1024、0xff+1、50% of 380、sqrt(2)、2^10。结果排第一，↩ 或 ⌘C 复制。")
                row("端口和进程", "process", "port 1420：看谁占着这个端口；只打 port 列出所有在监听的。kill chrome：按名字找进程。↩ 或 ⌘⌫ 结束，⌘O 里能强制结束。只看得到你自己的进程。")
                row("Dock 锁定", "docklock", "接了外接显示器时，把底部 Dock 锁在 MacBook 内置屏（没有内置屏就锁在主屏），鼠标碰到别的屏底边不会把 Dock 叫过去。只在 Dock 放在底部、至少两块屏时起作用，要「辅助功能」权限。")
                if model.config.isEnabled("docklock") {
                    Toggle(isOn: Binding(get: { model.config.dockLockAutoSnap }, set: { v in model.update { $0.dockLockAutoSnap = v } })) {
                        HStack(spacing: 6) {
                            Text("Dock 跑走了自动拉回")
                            Image(systemName: "questionmark.circle").foregroundStyle(.secondary)
                                .help("Dock 已经在别的屏上时，等鼠标停下半秒，把光标挪到内置屏底边一下，把 Dock 叫回来，再放回原处。")
                        }
                    }
                    .padding(.leading, 20)
                }
            }
        }
    }

    private func row(_ title: String, _ key: String, _ help: String) -> some View {
        Toggle(isOn: model.enabled(key)) {
            HStack(spacing: 6) {
                Text(title)
                Image(systemName: "questionmark.circle").foregroundStyle(.secondary).help(help)
            }
        }
    }
}

/// 没搜到 app 时底下给的几项：名字 + 命令（和在面板里打的一样）
struct FallbackSection: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let list = model.config.fallbacks
        Section {
            ListBox(count: list.count, columns: [ListColumn(title: "名字", width: 140), ListColumn(title: "命令", mono: true)], rows: 4.5,
                    cell: { i, col in ListCell(text: col == 0 ? list[i].name : list[i].run, dim: col == 1) },
                    open: { i in edit(i) },
                    add: { edit(nil) },
                    remove: { i in model.update { if $0.fallbacks.indices.contains(i) { $0.fallbacks.remove(at: i) } } },
                    extra: { st in
                        AnyView(HStack(spacing: 0) {
                            Button { if let i = st.row, i > 0 { move(i, -1); st.row = i - 1 } } label: { Image(systemName: "chevron.up").frame(width: 22, height: 18) }
                                .disabled((st.row ?? 0) == 0).help("上移")
                            Button { if let i = st.row, i < list.count - 1 { move(i, 1); st.row = i + 1 } } label: { Image(systemName: "chevron.down").frame(width: 22, height: 18) }
                                .disabled(st.row.map { $0 >= list.count - 1 } ?? true).help("下移")
                        })
                    })
        } header: {
            Text("没搜到时")
        } footer: {
            Text("直接打字没搜到 app 时，底下按顺序给这几项，↩ 走第一项。命令和在面板里打的一样，{q} 换成你打的字，比如 fd {q}、j {q}、bd {q}、> {q}。点 + 添加，双击一行修改。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    func edit(_ i: Int?) {
        let f = i.flatMap { model.config.fallbacks.indices.contains($0) ? model.config.fallbacks[$0] : nil }
        SettingsUI.sheet { close in
            FallbackSheet(fallback: f, save: { n in
                model.update { c in
                    if let i { if c.fallbacks.indices.contains(i) { c.fallbacks[i] = n } } else { c.fallbacks.append(n) }
                }
            }, close: close)
        }
    }

    func move(_ i: Int, _ d: Int) {
        model.update { c in
            let j = i + d
            guard c.fallbacks.indices.contains(i), c.fallbacks.indices.contains(j) else { return }
            c.fallbacks.swapAt(i, j)
        }
    }
}

/// 藏菜单栏图标（macOS 27），照 Thaw：拖进「下沉框」的藏起来，点菜单栏上的「○○○」打开
struct MenuBarPage: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject var feature: MenuBarFeature
    @StateObject private var list = ItemList()   // 不用 @State：这套工具链的宏插件不稳

    final class ItemList: ObservableObject {
        @Published var all: [MenuBarHiding.Item] = []
        @Published var loading = true
    }

    var body: some View {
        let hidden = feature.hidden
        let shown = list.all.filter { !hidden.contains($0) }
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("menubar"))
                Stepper(value: Binding(get: { model.config.menubarPerRow }, set: { v in model.update { $0.menubarPerRow = v } }), in: 3...20) {
                    LabeledContent("下沉框每行最多", value: "\(model.config.menubarPerRow) 个")
                }
                if let p = feature.problem { Text(p).font(.caption).foregroundStyle(.red) }
            } footer: {
                Text("放进下沉框的图标不在菜单栏上显示，点菜单栏上的「○○○」在下面弹出来，点一个就临时放回菜单栏、打开它的菜单。把一行拖到另一栏，或者点右边的箭头。一个 app 的图标会一起藏；不在「应用程序」里的 app 有藏起来的图标时也会被藏。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("菜单栏上") {
                if list.loading { ProgressView().controlSize(.small) }
                else if shown.isEmpty { dropHint("把下沉框里的拖到这里，放回菜单栏") }
                ForEach(shown, id: \.key) { i in row(i, hidden: false) }
            }
            .dropDestination(for: String.self) { keys, _ in
                feature.setHidden(hidden.filter { !keys.contains($0.key) }); return true
            }
            Section("下沉框") {
                if hidden.isEmpty { dropHint("把要藏的拖到这里") }
                ForEach(hidden, id: \.key) { i in
                    row(i, hidden: true)
                        .dropDestination(for: String.self) { keys, _ in insert(keys, before: i); return true }
                }
            }
            .dropDestination(for: String.self) { keys, _ in insert(keys, before: nil); return true }
        }
        .task { list.all = await feature.menuBarItems(); list.loading = false }
    }

    /// 拖进下沉框：放在 before 前面（nil 就放最后），已经在框里的就是挪位置
    private func insert(_ keys: [String], before: MenuBarHiding.Item?) {
        let moving = keys.map(MenuBarHiding.Item.init(key:))
        var rest = feature.hidden.filter { !moving.contains($0) }
        let at = before.flatMap { rest.firstIndex(of: $0) } ?? rest.count
        rest.insert(contentsOf: moving, at: at)
        feature.setHidden(rest)
    }

    private func row(_ i: MenuBarHiding.Item, hidden: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
            if let img = feature.icon(i) {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fit).frame(width: 18, height: 18)
            }
            Text(feature.title(i))
            Spacer()
            Button {
                hidden ? feature.setHidden(feature.hidden.filter { $0 != i }) : feature.setHidden(feature.hidden + [i])
            } label: { Image(systemName: hidden ? "arrow.up.circle" : "arrow.down.circle") }
                .buttonStyle(.borderless)
                .help(hidden ? "放回菜单栏" : "放进下沉框")
        }
        .contentShape(Rectangle())
        .draggable(i.key)
    }

    private func dropHint(_ t: String) -> some View {
        Text(t).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 28)
    }
}
