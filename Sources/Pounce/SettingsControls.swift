import AppKit
import SwiftUI
import UniformTypeIdentifiers
import PounceCore

// 设置页用到的小控件

/// 原生问号。自己画提示，不走 Toggle 里失效的系统 toolTip。
struct HelpTip: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> HelpTipImageView { HelpTipImageView(text: text) }
    func updateNSView(_ view: HelpTipImageView, context: Context) { view.text = text }
}

@MainActor
final class HelpTipImageView: NSImageView {
    var text: String
    private let tip = NameTip()

    init(text: String) {
        self.text = text
        super.init(frame: .zero)
        image = NSImage(systemSymbolName: "questionmark.circle", accessibilityDescription: text)
        image?.isTemplate = true
        contentTintColor = .secondaryLabelColor
        imageScaling = .scaleProportionallyUpOrDown
        setAccessibilityLabel(text)
    }

    required init?(coder: NSCoder) { nil }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    override func mouseEntered(with event: NSEvent) { tip.show(text, under: self, maxWidth: 320) }
    override func mouseExited(with event: NSEvent) { tip.hide() }
}

// 注意：本机只有 Command Line Tools，没有 SwiftUIMacros 插件，@State（宏）编译不过。
// 视图自己的状态一律放进 ObservableObject，用 @StateObject 持有。

/// 视图的临时状态（输入框文字、提示语等）
final class FieldState: ObservableObject {
    @Published var text = ""
    @Published var text2 = ""
    @Published var text3 = ""
    @Published var problem: String?
    @Published var note: String?
    @Published var flag = false
    @Published var number: Double?
    @Published var tick = 0
}

/// 文本框：按回车或离开时才提交（不是每打一个字写一次文件）。validate 返回错误说明时不提交、恢复原值。
/// 输入框改了还没存的内容。输入框只在回车、失去焦点时存；点按钮时焦点不会离开输入框，
/// 所以要读配置的按钮（测试连接等）、切页、关窗口前先 flush，把正在打的字存进去。
@MainActor
enum PendingEdits {
    private static var items: [ObjectIdentifier: () -> Void] = [:]
    static func set(_ owner: AnyObject, _ save: @escaping () -> Void) { items[ObjectIdentifier(owner)] = save }
    static func clear(_ owner: AnyObject) { items[ObjectIdentifier(owner)] = nil }
    static func flush() {
        let all = Array(items.values)
        items.removeAll()
        all.forEach { $0() }
    }
}

struct CommitField: View {
    let title: String
    let value: String
    var prompt: String? = nil
    var width: CGFloat? = nil
    var validate: (String) -> String? = { _ in nil }
    let commit: (String) -> Void

    @StateObject private var st = FieldState()
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            TextField(title, text: $st.text, prompt: prompt.map { Text($0) })
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .multilineTextAlignment(.leading)   // 分组 Form 里默认靠右，改成靠左
                .focused($focused)
                .frame(width: width)
                .onSubmit(submit)
                .onChange(of: focused) { _, f in if !f { submit() } }
                .onAppear { st.text = value }
                .onChange(of: value) { _, v in if !focused { st.text = v } }
                .onChange(of: st.text) { _, _ in if focused { PendingEdits.set(st) { submit() } } }
            if let p = st.problem { Text(p).font(.caption).foregroundStyle(.red) }
        }
    }

    private func submit() {
        PendingEdits.clear(st)
        let t = st.text.trimmingCharacters(in: .whitespaces)
        guard t != value else { st.problem = nil; return }
        if let p = validate(t) { st.problem = p; st.text = value; return }
        st.problem = nil
        commit(t)
    }

    /// 开头词：不能空、不能有空格
    static func prefixRule(_ s: String) -> String? {
        if s.isEmpty { return "不能为空" }
        if s.contains(" ") { return "不能有空格" }
        return nil
    }
}

/// 热键录制：点一下，再按组合键。存成 "cmd+shift+v"。
struct HotKeyField: View {
    let value: String
    let commit: (String) -> Void
    @StateObject private var st = FieldState()

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HotKeyRecorder(value: value, onRecord: { s in st.problem = nil; commit(s) }, onProblem: { st.problem = $0 })
                .frame(width: 150, height: 24)
            if let p = st.problem { Text(p).font(.caption).foregroundStyle(.red) }
        }
    }
}

struct HotKeyRecorder: NSViewRepresentable {
    let value: String
    let onRecord: (String) -> Void
    let onProblem: (String) -> Void

    func makeNSView(context: Context) -> RecorderButton {
        let b = RecorderButton()
        b.onRecord = onRecord
        b.onProblem = onProblem
        b.value = value
        return b
    }
    func updateNSView(_ b: RecorderButton, context: Context) {
        b.onRecord = onRecord
        b.onProblem = onProblem
        if !b.recording { b.value = value }
    }
}

final class RecorderButton: NSButton {
    var onRecord: (String) -> Void = { _ in }
    var onProblem: (String) -> Void = { _ in }
    var value = "" { didSet { refresh() } }
    private(set) var recording = false

    init() {
        super.init(frame: .zero)
        bezelStyle = .push
        setButtonType(.momentaryPushIn)
        target = self
        action = #selector(clicked)
        refresh()
    }
    required init?(coder: NSCoder) { nil }

    override var acceptsFirstResponder: Bool { true }

    @objc private func clicked() {
        if recording { stop(); return }
        recording = true
        // 录制期间先放掉全局热键，不然按 ⌘Space 之类会被 Pounce 自己截走
        HotKeyCenter.shared.unregisterAll()
        window?.makeFirstResponder(self)
        refresh()
    }

    private func stop() {
        guard recording else { return }
        recording = false
        (NSApp.delegate as? AppDelegate)?.registerHotkeys()
        refresh()
    }

    private func refresh() {
        title = recording ? "请按组合键…" : (HotKeyCenter.parse(value)?.display ?? (value.isEmpty ? "点一下录制" : value))
    }

    override func resignFirstResponder() -> Bool {
        stop()
        return super.resignFirstResponder()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording, event.type == .keyDown else { return super.performKeyEquivalent(with: event) }
        handle(event)
        return true
    }

    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        handle(event)
    }

    private func handle(_ e: NSEvent) {
        let f = e.modifierFlags.intersection([.command, .control, .option, .shift])
        if e.keyCode == 53 && f.isEmpty { stop(); return }   // Esc 取消
        guard let key = Self.keyName(e.keyCode) else { onProblem("这个键不支持"); return }
        let fkey = key.hasPrefix("f") && key.count > 1
        if f.isEmpty && !fkey { onProblem("要带 ⌘ ⌥ ⌃ ⇧ 中的一个"); return }
        var parts: [String] = []
        if f.contains(.command) { parts.append("cmd") }
        if f.contains(.control) { parts.append("ctrl") }
        if f.contains(.option) { parts.append("alt") }
        if f.contains(.shift) { parts.append("shift") }
        let s = (parts + [key]).joined(separator: "+")
        value = s
        stop()
        onRecord(s)
    }

    /// keyCode → 配置里的键名（HotKeyCenter.keyCodes 反查）
    static func keyName(_ code: UInt16) -> String? {
        let preferred: Set<String> = ["return", "escape"]
        var found: String?
        for (k, v) in HotKeyCenter.keyCodes where v == UInt32(code) {
            if found == nil || preferred.contains(k) { found = k }
        }
        return found
    }
}

enum SettingsUI {
    /// 选文件夹，返回 ~ 缩写过的路径
    @MainActor static func chooseFolder(startingAt start: String? = nil) -> String? {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.allowsMultipleSelection = false
        p.directoryURL = URL(fileURLWithPath: start.map(Paths.expand) ?? Paths.home)
        guard p.runModal() == .OK, let u = p.url else { return nil }
        return Paths.shorten(u.path)
    }

    @MainActor static func chooseApp() -> URL? {
        let p = NSOpenPanel()
        p.canChooseFiles = true
        p.canChooseDirectories = false
        p.allowedContentTypes = [.applicationBundle]
        p.directoryURL = URL(fileURLWithPath: "/Applications")
        guard p.runModal() == .OK else { return nil }
        return p.url
    }

    /// 要确认的操作
    @MainActor static func confirm(_ text: String, info: String = "", ok: String) -> Bool {
        let a = NSAlert()
        a.messageText = text
        a.informativeText = info
        a.addButton(withTitle: ok)
        a.addButton(withTitle: "取消")
        a.buttons.first?.hasDestructiveAction = true
        return a.runModal() == .alertFirstButtonReturn
    }

    static func appName(path: String) -> String {
        (FileManager.default.displayName(atPath: path) as NSString).deletingPathExtension
    }

    static func appName(bundleID: String) -> String {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return bundleID }
        return appName(path: u.path)
    }

    static func openSystemSettings(_ anchor: String) {
        if let u = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") { NSWorkspace.shared.open(u) }
    }
}
