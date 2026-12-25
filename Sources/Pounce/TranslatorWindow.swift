import AppKit
import AVFoundation
import Carbon
import PounceCore

/// 翻译小窗：默认只显示译文；展开后是「原文 + 语言栏 + 译文」。出现在鼠标附近，失焦隐藏，可钉住。
/// 按键：↩ 替换选中文字（原文框里 ↩ 是翻译，⇧↩/⌥↩ 换行）；⌘C 没选中字时复制译文；Esc 关闭。
@MainActor
final class TranslatorWindow: NSObject, NSTextViewDelegate {
    static let width: CGFloat = 440
    static let historyMenuLimit = 30

    unowned let feature: TranslateFeature
    let panel = TranslatorPanel(width: TranslatorWindow.width)
    let root = NSStackView()
    let sourceBox = TranslatorTextBox(editable: true, minHeight: 40, maxHeight: 160)
    let resultBox = TranslatorTextBox(editable: false, minHeight: 20, maxHeight: 420)
    let detectedLabel = TranslatorUI.label(12, .tertiaryLabelColor)
    let providerLabel = TranslatorUI.label(12, .secondaryLabelColor)
    let spinner = NSProgressIndicator()
    let sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let targetPopup = NSPopUpButton(frame: .zero, pullsDown: false)
    var sourceSection: NSView!
    var languageBar: NSView!
    var pinButton: NSButton!
    var expandButton: NSButton!
    var speakButton: NSButton!

    var pinned = false
    var heldForClipboard = false            // ⌘⇧V 开着剪贴板窗口时不收起
    var savedSourceRange: NSRange?
    /// 正在读钥匙串：系统要密码的框会抢走焦点，这时不收起
    var heldForKeychain = false
    /// 这次运行里用户拖到过的位置（左上角）。⌘⇧F 用它，没拖过就放鼠标旁边
    var draggedTopLeft: NSPoint?
    var programmaticMove = false
    enum Placement { case nearMouse, dragged }
    /// 用户选的模式（本次运行有效）；读不到选中文字时会临时展开
    var expanded = false
    var resultText = ""
    var detected: TranslateLanguage?
    var task: Task<Void, Never>?
    let speech = AVSpeechSynthesizer()

    init(feature: TranslateFeature) {
        self.feature = feature
        super.init()
        buildUI()
        panel.onKey = { [weak self] e in self?.handle(e) ?? false }
        NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: panel, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.programmaticMove, self.panel.isVisible else { return }
                self.draggedTopLeft = NSPoint(x: self.panel.frame.minX, y: self.panel.frame.maxY)
            }
        }
        // 焦点去了 Pounce 自己的窗口（主面板、剪贴板窗口、设置）时留着；点到别的 app（Pounce 没有键盘焦点了）才收起
        NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.panel.isVisible, !self.pinned, !self.heldForClipboard, !self.heldForKeychain else { return }
                    if NSApp.keyWindow == nil { self.hide() }
                }
            }
        }
        if let r = feature.history.latest { show(r) } else { render(status: nil) }
    }

    // MARK: 入口

    /// 翻译给定文字
    func translate(_ text: String) {
        sourceBox.string = text
        present(.nearMouse)   // 不管长短都放鼠标旁边
        start()
    }

    /// 读 API Key。重装后第一次会弹系统的密码框（读的时候这里是卡住的），填完把小窗拿回来
    private func readKey() -> String? {
        heldForKeychain = true
        let began = Date()
        let key = feature.apiKey
        guard Date().timeIntervalSince(began) > 0.3 else { heldForKeychain = false; return key }   // 没弹框
        panel.makeKeyAndOrderFront(nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            heldForKeychain = false
            if panel.isVisible { panel.makeKeyAndOrderFront(nil) }
        }
        return key
    }

    /// 没读到选中文字：展开原文框让用户自己输入
    func showInput(message: String) {
        setSections(visible: true)
        present()
        if sourceBox.string.isEmpty || resultText.isEmpty { render(status: nil, error: message) }
        panel.makeFirstResponder(sourceBox.textView)
    }

    /// ⌘⇧F：显示上一次的结果，也能自己输入
    func showLast() {
        present(draggedTopLeft == nil ? .nearMouse : .dragged)
        if expanded { panel.makeFirstResponder(sourceBox.textView) }
    }

    func historyCleared() {
        if feature.history.latest == nil && !panel.isVisible {
            sourceBox.string = ""
            resultText = ""
            render(status: nil)
        }
    }

    func hide() {
        panel.orderOut(nil)
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate) }
        setSections(visible: expanded)   // 临时展开的下次恢复成用户选的
    }

    // MARK: 界面

    func buildUI() {
        let effect = NSVisualEffectView()
        effect.material = .popover
        effect.state = .active
        effect.blendingMode = .behindWindow
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        panel.contentView = effect

        root.orientation = .vertical
        root.alignment = .leading
        root.spacing = 8
        root.edgeInsets = NSEdgeInsets(top: 8, left: 14, bottom: 10, right: 14)
        root.translatesAutoresizingMaskIntoConstraints = false
        effect.addSubview(root)
        NSLayoutConstraint.activate([
            root.leadingAnchor.constraint(equalTo: effect.leadingAnchor),
            root.trailingAnchor.constraint(equalTo: effect.trailingAnchor),
            root.topAnchor.constraint(equalTo: effect.topAnchor),
            root.bottomAnchor.constraint(equalTo: effect.bottomAnchor),
            effect.widthAnchor.constraint(equalToConstant: Self.width),
        ])

        pinButton = TranslatorUI.button("pin", "钉住（失焦不隐藏）", self, #selector(togglePin))
        expandButton = TranslatorUI.button("rectangle.expand.vertical", "显示原文和语言", self, #selector(toggleExpand))
        let historyButton = TranslatorUI.button("clock", "翻译记录", self, #selector(showHistory(_:)))
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let top = TranslatorUI.hstack([pinButton, providerLabel, spinner, TranslatorUI.spacer(), expandButton, historyButton])

        // 原文
        sourceBox.textView.delegate = self
        let sourceFoot = TranslatorUI.hstack([detectedLabel, TranslatorUI.spacer()])
        let src = NSStackView(views: [sourceBox, sourceFoot])
        src.orientation = .vertical
        src.alignment = .leading
        src.spacing = 4
        src.translatesAutoresizingMaskIntoConstraints = false
        sourceBox.widthAnchor.constraint(equalTo: src.widthAnchor).isActive = true
        sourceFoot.widthAnchor.constraint(equalTo: src.widthAnchor).isActive = true
        sourceSection = src

        // 语言栏
        setupPopup(sourcePopup, auto: "自动识别")
        setupPopup(targetPopup, auto: "自动选择")
        let swap = TranslatorUI.button("arrow.left.arrow.right", "交换语言", self, #selector(swapLanguages))
        let bar = TranslatorUI.hstack([sourcePopup, swap, targetPopup], spacing: 8)
        sourcePopup.widthAnchor.constraint(equalTo: targetPopup.widthAnchor).isActive = true
        languageBar = bar

        // 译文 + 按钮
        speakButton = TranslatorUI.button("speaker.wave.2", "朗读译文", self, #selector(speak))
        let copy = TranslatorUI.button("doc.on.doc", "复制译文 ⌘C", self, #selector(copyResult))
        let replace = TranslatorUI.button("arrow.uturn.left.square", "替换选中文字 ↩", self, #selector(replaceSelection))
        let actions = TranslatorUI.hstack([speakButton, copy, replace, TranslatorUI.spacer()])

        let sep1 = NSBox(), sep2 = NSBox()
        sep1.boxType = .separator
        sep2.boxType = .separator
        for v in [top, sourceSection!, sep1, languageBar!, sep2, resultBox, actions] {
            root.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: root.widthAnchor, constant: -(root.edgeInsets.left + root.edgeInsets.right)).isActive = true
        }
        sectionViews = [sourceSection, sep1, languageBar, sep2]
        setSections(visible: expanded)
    }

    var sectionViews: [NSView] = []

    func setupPopup(_ p: NSPopUpButton, auto: String) {
        p.isBordered = false
        p.font = .systemFont(ofSize: 12)
        p.translatesAutoresizingMaskIntoConstraints = false
        p.removeAllItems()
        for l in [TranslateLanguage.auto] + TranslateLanguage.concrete {
            let it = NSMenuItem(title: l == .auto ? auto : l.displayName, action: nil, keyEquivalent: "")
            it.representedObject = l.rawValue
            p.menu?.addItem(it)
        }
        p.target = self
        p.action = #selector(languageChanged)
    }

    func setSections(visible: Bool) {
        sectionViews.forEach { $0.isHidden = !visible }
        expandButton?.image = TranslatorUI.image(visible ? "rectangle.compress.vertical" : "rectangle.expand.vertical", "")
        expandButton?.toolTip = visible ? "只显示译文" : "显示原文和语言"
        if panel.isVisible { relayout() }
    }

    // MARK: 位置和大小

    func present(_ placement: Placement = .nearMouse) {
        relayout()
        if !(pinned && panel.isVisible) {
            switch placement {
            case .nearMouse: positionNearMouse()
            case .dragged: positionDragged()
            }
        }
        panel.makeKeyAndOrderFront(nil)
    }

    /// 回到拖到过的位置；那块屏幕已经不在了（拔了外接显示器）就放鼠标旁边
    func positionDragged() {
        guard let tl = draggedTopLeft else { positionNearMouse(); return }
        let size = panel.frame.size
        let r = NSRect(x: tl.x, y: tl.y - size.height, width: size.width, height: size.height)
        guard let screen = NSScreen.screens.first(where: { $0.visibleFrame.intersects(r) }) else {
            draggedTopLeft = nil
            positionNearMouse()
            return
        }
        setFrame(r, in: screen.visibleFrame)
    }

    func screenFrame() -> NSRect {
        let mouse = NSEvent.mouseLocation
        let s = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        return s?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
    }

    func positionNearMouse() {
        let m = NSEvent.mouseLocation
        let size = panel.frame.size
        setFrame(NSRect(x: m.x - 24, y: m.y - size.height - 18, width: size.width, height: size.height), in: screenFrame())
    }

    /// 按内容调高度，顶边不动
    func relayout() {
        guard let content = panel.contentView else { return }
        content.layoutSubtreeIfNeeded()
        sourceBox.updateHeight()
        resultBox.updateHeight()
        content.layoutSubtreeIfNeeded()
        let vf = panel.isVisible ? (panel.screen?.visibleFrame ?? screenFrame()) : screenFrame()
        let h = min(max(root.fittingSize.height, 80), vf.height * 0.8)
        let f = panel.frame
        setFrame(NSRect(x: f.minX, y: f.maxY - h, width: Self.width, height: h), in: vf)
    }

    func setFrame(_ r: NSRect, in vf: NSRect) {
        var r = r
        r.origin.x = min(max(r.origin.x, vf.minX + 8), vf.maxX - r.width - 8)
        r.origin.y = min(max(r.origin.y, vf.minY + 8), vf.maxY - r.height - 8)
        programmaticMove = true
        panel.setFrame(r.integral, display: true)
        programmaticMove = false
    }

    // MARK: 翻译

    func selected(_ p: NSPopUpButton) -> TranslateLanguage {
        (p.selectedItem?.representedObject as? String).flatMap(TranslateLanguage.init(rawValue:)) ?? .auto
    }

    func select(_ l: TranslateLanguage, in p: NSPopUpButton) {
        if let i = p.itemArray.firstIndex(where: { ($0.representedObject as? String) == l.rawValue }) { p.selectItem(at: i) }
    }

    func currentTarget() -> TranslateLanguage {
        let src = selected(sourcePopup)
        return TranslateLanguage.resolveTarget(requested: selected(targetPopup),
                                               detected: src == .auto ? detected : src,
                                               preferred: feature.settings.preferred)
    }

    func start() {
        task?.cancel()
        let text = sourceBox.string.trimmingCharacters(in: .whitespacesAndNewlines)
        detected = TranslateLanguage.detect(text)
        refreshDetected()
        resultText = ""
        guard !text.isEmpty else { spinner.stopAnimation(nil); render(status: nil); return }

        let src = selected(sourcePopup)
        let target = currentTarget()
        let settings = feature.settings
        let key = readKey()
        providerLabel.stringValue = "\(settings.displayName) · 译成\(target.displayName)"
        spinner.startAnimation(nil)
        render(status: text.count > TranslateAPI.maxSourceChars ? "原文超过 \(TranslateAPI.maxSourceChars) 字，只翻前面部分…" : "正在翻译…")

        let stream = feature.client.translate(text: text, source: src, target: target, settings: settings, apiKey: key)
        let sourceLang = src == .auto ? detected : src
        task = Task { @MainActor [weak self] in
            do {
                for try await piece in stream {
                    guard let self else { return }
                    self.resultText += piece
                    self.render(status: nil)
                }
                guard let self else { return }
                self.resultText = self.resultText.trimmingCharacters(in: .whitespacesAndNewlines)
                self.spinner.stopAnimation(nil)
                self.render(status: nil)
                self.save(source: text, sourceLanguage: sourceLang, target: target, provider: settings.displayName)
            } catch is CancellationError {
                return
            } catch {
                guard let self else { return }
                self.spinner.stopAnimation(nil)
                self.render(status: nil, error: error.localizedDescription)
            }
        }
    }

    func render(status: String?, error: String? = nil) {
        if let error {
            resultBox.string = resultText.isEmpty ? error : resultText + "\n\n" + error
            resultBox.textColor = .systemRed
        } else if resultText.isEmpty {
            resultBox.string = status ?? "选中文字后按 ⌘⇧D 翻译；或展开原文框，输入后按 ↩。"
            resultBox.textColor = .secondaryLabelColor
        } else {
            resultBox.string = resultText
            resultBox.textColor = .labelColor
        }
        relayout()
    }

    func refreshDetected() {
        detectedLabel.stringValue = detected.map { "识别为 \($0.displayName)" } ?? ""
    }

    func save(source: String, sourceLanguage: TranslateLanguage?, target: TranslateLanguage, provider: String) {
        guard !resultText.isEmpty else { return }
        do {
            try feature.history.add(TranslateRecord(source: source, result: resultText, sourceLanguage: sourceLanguage,
                                                    target: target, provider: provider))
        } catch {
            NSLog("Pounce: 保存翻译记录失败：%@", error.localizedDescription)
        }
    }

    func show(_ r: TranslateRecord) {
        task?.cancel()
        spinner.stopAnimation(nil)
        sourceBox.string = r.source
        detected = r.sourceLanguage
        refreshDetected()
        resultText = r.result
        providerLabel.stringValue = "\(r.provider) · 译成\(r.target.displayName)"
        render(status: nil)
    }

    // MARK: 按键

    func handle(_ e: NSEvent) -> Bool {
        let tv = panel.firstResponder as? NSTextView
        if tv?.hasMarkedText() == true { return false }   // 输入法组字时都交给输入法
        let mods = e.modifierFlags.intersection([.command, .option, .control, .shift])
        let inSource = tv === sourceBox.textView
        switch Int(e.keyCode) {
        case kVK_Escape where mods.isEmpty:
            hide()
            return true
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if inSource { return false }          // 原文框里交给 doCommandBy：↩ 翻译，⇧↩/⌥↩ 换行
            guard mods.isEmpty else { return false }
            replaceSelection()
            return true
        case kVK_ANSI_C where mods == .command:
            if let tv, tv.selectedRange().length > 0 { return EditKeys.handle(e, in: panel) }   // 选中了字就复制选中的
            copyResult()
            return true
        default:
            return EditKeys.handle(e, in: panel)
        }
    }

    func textView(_ textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        guard sel == #selector(NSResponder.insertNewline(_:)) else { return false }
        let mods = NSApp.currentEvent?.modifierFlags.intersection([.shift, .option]) ?? []
        if mods.isEmpty { start(); return true }
        textView.insertNewlineIgnoringFieldEditor(nil)
        return true
    }

    func textDidChange(_ n: Notification) { relayout() }

    // MARK: 按钮

    @objc func togglePin() {
        pinned.toggle()
        pinButton.image = TranslatorUI.image(pinned ? "pin.fill" : "pin", "")
        pinButton.contentTintColor = pinned ? .controlAccentColor : .secondaryLabelColor
        pinButton.toolTip = pinned ? "取消钉住" : "钉住（失焦不隐藏）"
    }

    @objc func toggleExpand() {
        expanded = sectionViews.first?.isHidden ?? true
        setSections(visible: expanded)
        if expanded { panel.makeFirstResponder(sourceBox.textView) }
    }

    @objc func languageChanged() { start() }

    @objc func swapLanguages() {
        let src = selected(sourcePopup)
        let target = currentTarget()
        select(target, in: sourcePopup)
        select(src == .auto ? (detected ?? .auto) : src, in: targetPopup)
        if !resultText.isEmpty { sourceBox.string = resultText }
        start()
    }

    @objc func copyResult() {
        guard !resultText.isEmpty else { return }
        Paster.copy(resultText, secret: false)
        let old = providerLabel.stringValue
        providerLabel.stringValue = "已复制译文"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            if self?.providerLabel.stringValue == "已复制译文" { self?.providerLabel.stringValue = old }
        }
    }

    /// 把译文粘回原 app，替换选中的文字
    @objc func replaceSelection() {
        guard !resultText.isEmpty else { return }
        let text = resultText
        hide()
        if !Paster.paste(text, secret: false, restore: true) {
            _ = Paster.isTrusted(prompt: true)
            Features.shared.notify("已复制译文。直接替换需要「辅助功能」权限：系统设置 → 隐私与安全性 → 辅助功能 → 打开 Pounce")
        }
    }

    @objc func speak() {
        if speech.isSpeaking { speech.stopSpeaking(at: .immediate); return }
        guard !resultText.isEmpty else { return }
        let u = AVSpeechUtterance(string: resultText)
        if let code = TranslateLanguage.detect(resultText)?.speechCode { u.voice = AVSpeechSynthesisVoice(language: code) }
        speech.speak(u)
    }

    @objc func showHistory(_ sender: NSButton) {
        let menu = NSMenu()
        let rs = feature.history.all.prefix(Self.historyMenuLimit)
        if rs.isEmpty {
            let it = NSMenuItem(title: "还没有翻译记录", action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it)
        }
        for r in rs {
            let it = NSMenuItem(title: "\(Self.preview(r.source))  →  \(Self.preview(r.result))", action: #selector(loadRecord(_:)), keyEquivalent: "")
            it.target = self
            it.representedObject = r.id
            it.toolTip = "\(r.provider) · \(r.target.displayName)"
            menu.addItem(it)
        }
        if !rs.isEmpty {
            menu.addItem(.separator())
            let c = NSMenuItem(title: "清空翻译记录", action: #selector(clearHistory), keyEquivalent: "")
            c.target = self
            menu.addItem(c)
        }
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc func loadRecord(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID, let r = feature.history.all.first(where: { $0.id == id }) else { return }
        show(r)
    }

    @objc func clearHistory() { feature.clearHistory() }

    static func preview(_ s: String) -> String {
        let one = s.split(whereSeparator: \.isNewline).joined(separator: " ")
        return one.count > 28 ? String(one.prefix(28)) + "…" : one
    }
}

extension TranslatorWindow: ClipboardTarget {
    var canReceiveClipboard: Bool { panel.isVisible }

    func holdForClipboard() {
        savedSourceRange = panel.firstResponder === sourceBox.textView ? sourceBox.textView.selectedRange() : nil
        heldForClipboard = true
    }

    func releaseFromClipboard(refocus: Bool) {
        guard heldForClipboard else { return }
        heldForClipboard = false
        guard panel.isVisible else { return }
        if refocus {
            panel.makeKeyAndOrderFront(nil)
            if !sourceSection.isHidden { panel.makeFirstResponder(sourceBox.textView) }
        } else if NSApp.keyWindow == nil, !pinned {
            hide()
        }
    }

    /// 填进原文框的光标处（选中了字就替换）；原文框没展开就先展开
    func insertFromClipboard(_ text: String) {
        if sourceSection.isHidden { setSections(visible: true) }
        let tv = sourceBox.textView
        let len = (tv.string as NSString).length
        var r = savedSourceRange ?? NSRange(location: len, length: 0)
        if r.location > len { r = NSRange(location: len, length: 0) }
        if NSMaxRange(r) > len { r.length = len - r.location }
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(tv)
        tv.insertText(text, replacementRange: r)
        savedSourceRange = nil
        relayout()
    }
}
