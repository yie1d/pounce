import AppKit
import SwiftUI
import PounceCore

// 设置页的编辑小窗（sheet）：列表里点 + 或双击一行时弹出，填好检查通过才能保存。

private func trimmed(_ s: String) -> String { s.trimmingCharacters(in: .whitespaces) }

/// 小窗底部：错误提示 + 按钮
private struct SheetFooter<Extra: View>: View {
    let problem: String?
    let showProblem: Bool
    let close: () -> Void
    let save: () -> Void
    @ViewBuilder let extra: () -> Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showProblem, let p = problem {
                Label(p, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.callout)
            }
            HStack {
                extra()
                Spacer()
                Button("取消", action: close).keyboardShortcut(.cancelAction)
                Button("保存") { save(); close() }.keyboardShortcut(.defaultAction).disabled(problem != nil)
            }
        }
    }
}

// MARK: 搜索引擎

struct WebEngineSheet: View {
    let isNew: Bool
    let others: [WebEngine]
    let save: (WebEngine) -> Void
    let close: () -> Void
    @StateObject private var st: FieldState

    init(engine: WebEngine?, others: [WebEngine], save: @escaping (WebEngine) -> Void, close: @escaping () -> Void) {
        isNew = engine == nil
        self.others = others
        self.save = save
        self.close = close
        let s = FieldState()
        s.text = engine?.template ?? ""
        s.text2 = engine?.name ?? ""
        s.text3 = engine?.prefix ?? ""
        _st = StateObject(wrappedValue: s)
    }

    var engine: WebEngine { WebEngine(prefix: trimmed(st.text3), name: trimmed(st.text2), template: trimmed(st.text)) }
    /// 只看网址对不对（「试一下」用）
    var urlOK: Bool { WebEngine(prefix: "x", name: "x", template: engine.template).problem(others: []) == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "添加搜索引擎" : "编辑搜索引擎").font(.headline)
            Form {
                TextField("网址", text: $st.text, prompt: Text("https://github.com/search?q={query}"))
                TextField("名字", text: $st.text2, prompt: Text("GitHub"))
                TextField("关键词", text: $st.text3, prompt: Text("gh"))
            }
            .formStyle(.columns)
            Text("网址里把要搜的字写成 {query}。在面板里打「关键词 空格 要搜的字」就用它搜。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SheetFooter(problem: engine.problem(others: others), showProblem: !isNew || !(st.text + st.text2 + st.text3).isEmpty,
                        close: close, save: { save(engine) }) {
                Button("试一下") {
                    if let u = URL(string: WebProvider.url(engine, "Pounce")) { NSWorkspace.shared.open(u) }
                }
                .disabled(!urlOK)
                .help("用浏览器打开，搜「Pounce」")
            }
        }
    }
}

// MARK: 一行 app：图标 + 名字 + 「选择…」

private struct AppRow: View {
    let path: String
    var detail: String? = nil
    let choose: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if path.isEmpty {
                Text("还没选").foregroundStyle(.secondary)
            } else if !AppRef.isPath(path) {
                Text(path).lineLimit(1).truncationMode(.middle)   // 不是 app 的目标（如主面板给文件起的别名）
            } else {
                Image(nsImage: Icons.file(path)).resizable().frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 1) {
                    Text(SettingsUI.appName(path: path))
                    if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Spacer()
            Button("选择 app…", action: choose)
        }
    }
}

// MARK: 别名

struct AliasSheet: View {
    let original: String?
    let taken: Set<String>
    let save: (_ name: String, _ appPath: String) -> Void
    let close: () -> Void
    @StateObject private var st: FieldState

    /// target：别名指向的 app 路径
    init(name: String?, target: String?, taken: Set<String>, save: @escaping (String, String) -> Void, close: @escaping () -> Void) {
        original = name
        self.taken = taken
        self.save = save
        self.close = close
        let s = FieldState()
        s.text = name ?? ""
        s.text2 = target ?? ""
        _st = StateObject(wrappedValue: s)
    }

    var problem: String? {
        let n = trimmed(st.text)
        if n.isEmpty { return "别名不能为空" }
        if n.contains(" ") { return "别名不能有空格" }
        if n != original && taken.contains(n) { return "别名「\(n)」已经有了" }
        if st.text2.isEmpty { return "还没选 app" }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(original == nil ? "添加别名" : "编辑别名").font(.headline)
            Form {
                TextField("别名", text: $st.text, prompt: Text("如 wx"))
                LabeledContent("打开") { AppRow(path: st.text2) { if let u = SettingsUI.chooseApp() { st.text2 = u.path } } }
            }
            .formStyle(.columns)
            SheetFooter(problem: problem, showProblem: original != nil || !st.text.isEmpty || !st.text2.isEmpty,
                        close: close, save: { save(trimmed(st.text), st.text2) }) { EmptyView() }
        }
    }
}

// MARK: 选一个 app（剪贴板不记的 app、「用 xx 打开」）

struct AppSheet: View {
    let title: String
    let isNew: Bool
    /// 用下拉菜单选（候选 app），nil = 只用「选择 app…」按钮
    let candidates: (() -> [URL])?
    /// 返回错误说明；nil = 可以保存
    let validate: (String) -> String?
    let save: (String) -> Void
    let close: () -> Void
    @StateObject private var st: FieldState

    init(title: String, path: String?, candidates: (() -> [URL])? = nil, validate: @escaping (String) -> String?,
         save: @escaping (String) -> Void, close: @escaping () -> Void) {
        self.title = title
        isNew = path == nil
        self.candidates = candidates
        self.validate = validate
        self.save = save
        self.close = close
        let s = FieldState()
        s.text = path ?? ""
        _st = StateObject(wrappedValue: s)
    }

    var problem: String? { st.text.isEmpty ? "还没选 app" : validate(st.text) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            if let candidates {
                Form {
                    LabeledContent("app") { AppPopup(value: st.text, candidates: candidates) { st.text = $0 }.fixedSize() }
                }
                .formStyle(.columns)
            } else {
                let id = st.text.isEmpty ? nil : Bundle(path: Paths.expand(st.text))?.bundleIdentifier
                AppRow(path: st.text, detail: id) { if let u = SettingsUI.chooseApp() { st.text = Paths.shorten(u.path) } }
            }
            SheetFooter(problem: problem, showProblem: !st.text.isEmpty, close: close, save: { save(st.text) }) { EmptyView() }
        }
    }
}

// MARK: 填一两行字（依赖目录名、类型词）

struct TextSheet: View {
    struct Field {
        let label: String
        let prompt: String
        var value = ""
        var locked = false
    }
    let title: String
    let note: String
    let fields: [Field]
    let isNew: Bool
    let validate: ([String]) -> String?
    let save: ([String]) -> Void
    let close: () -> Void
    @StateObject private var st: FieldState

    init(title: String, note: String = "", fields: [Field], isNew: Bool, validate: @escaping ([String]) -> String?,
         save: @escaping ([String]) -> Void, close: @escaping () -> Void) {
        self.title = title
        self.note = note
        self.fields = fields
        self.isNew = isNew
        self.validate = validate
        self.save = save
        self.close = close
        let s = FieldState()
        s.text = fields.first?.value ?? ""
        s.text2 = fields.count > 1 ? fields[1].value : ""
        _st = StateObject(wrappedValue: s)
    }

    var values: [String] { [trimmed(st.text), trimmed(st.text2)].prefix(fields.count).map { $0 } }

    func binding(_ i: Int) -> Binding<String> { i == 0 ? $st.text : $st.text2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(.headline)
            Form {
                ForEach(fields.indices, id: \.self) { i in
                    TextField(fields[i].label, text: binding(i), prompt: Text(fields[i].prompt)).disabled(fields[i].locked)
                }
            }
            .formStyle(.columns)
            if !note.isEmpty {
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            SheetFooter(problem: validate(values), showProblem: !isNew || !(st.text + st.text2).isEmpty,
                        close: close, save: { save(values) }) { EmptyView() }
        }
    }
}

struct FallbackSheet: View {
    let isNew: Bool
    let save: (Fallback) -> Void
    let close: () -> Void
    @StateObject private var st: FieldState

    init(fallback: Fallback?, save: @escaping (Fallback) -> Void, close: @escaping () -> Void) {
        isNew = fallback == nil
        self.save = save
        self.close = close
        let s = FieldState()
        s.text = fallback?.name ?? ""
        s.text2 = fallback?.run ?? ""
        _st = StateObject(wrappedValue: s)
    }

    var fallback: Fallback { Fallback(name: trimmed(st.text), run: trimmed(st.text2)) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(isNew ? "添加没搜到时的一项" : "编辑没搜到时的一项").font(.headline)
            Form {
                TextField("名字", text: $st.text, prompt: Text("GitHub 搜"))
                TextField("命令", text: $st.text2, prompt: Text("gh {q}"))
            }
            .formStyle(.columns)
            Text("名字显示在列表里，后面跟着你打的字。命令和在面板里打的一样，{q} 换成你打的字；没写 {q} 就接在命令后面。")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            SheetFooter(problem: fallback.problem, showProblem: !isNew || !(st.text + st.text2).isEmpty,
                        close: close, save: { save(fallback) }) { EmptyView() }
        }
    }
}
