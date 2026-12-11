import AppKit

/// 翻译小窗的面板：不抢焦点（原 app 还在前台，替换时直接粘回去），按键先过 onKey。
final class TranslatorPanel: NSPanel {
    /// 返回 true 表示吃掉这个键
    var onKey: ((NSEvent) -> Bool)?
    var onResignKey: (() -> Void)?

    init(width: CGFloat) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: width, height: 160),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: false)
        isFloatingPanel = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        isMovableByWindowBackground = true
        hidesOnDeactivate = false
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        animationBehavior = .utilityWindow
        isReleasedWhenClosed = false
    }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func resignKey() {
        super.resignKey()
        onResignKey?()
    }
    override func sendEvent(_ e: NSEvent) {
        if e.type == .keyDown, onKey?(e) == true { return }
        super.sendEvent(e)
    }
}

/// 小窗用到的小部件
@MainActor
enum TranslatorUI {
    static func button(_ symbol: String, _ tip: String, _ target: AnyObject, _ action: Selector) -> NSButton {
        let b = NSButton(image: image(symbol, tip), target: target, action: action)
        b.bezelStyle = .inline
        b.isBordered = false
        b.imagePosition = .imageOnly
        b.contentTintColor = .secondaryLabelColor
        b.toolTip = tip
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 26).isActive = true
        b.heightAnchor.constraint(equalToConstant: 24).isActive = true
        return b
    }

    static func image(_ symbol: String, _ tip: String) -> NSImage {
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: tip) ?? NSImage()
        return img.withSymbolConfiguration(.init(pointSize: 13, weight: .regular)) ?? img
    }

    static func hstack(_ views: [NSView], spacing: CGFloat = 6) -> NSStackView {
        let s = NSStackView(views: views)
        s.orientation = .horizontal
        s.alignment = .centerY
        s.spacing = spacing
        s.translatesAutoresizingMaskIntoConstraints = false
        s.setContentHuggingPriority(.required, for: .vertical)
        return s
    }

    static func spacer() -> NSView {
        let v = NSView()
        v.translatesAutoresizingMaskIntoConstraints = false
        v.setContentHuggingPriority(.init(1), for: .horizontal)
        v.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        return v
    }

    static func label(_ size: CGFloat, _ color: NSColor) -> NSTextField {
        let l = NSTextField(labelWithString: "")
        l.font = .systemFont(ofSize: size)
        l.textColor = color
        l.lineBreakMode = .byTruncatingTail
        l.setContentCompressionResistancePriority(.init(100), for: .horizontal)
        return l
    }
}

/// 文字少时按内容高度显示，超过 maxHeight 出滚动条
final class TranslatorTextBox: NSView {
    let textView: NSTextView
    private let scroll: NSScrollView
    private let minHeight: CGFloat
    private let maxHeight: CGFloat
    private var height: NSLayoutConstraint!

    init(editable: Bool, minHeight: CGFloat, maxHeight: CGFloat) {
        scroll = NSTextView.scrollableTextView()
        textView = (scroll.documentView as? NSTextView) ?? NSTextView()
        self.minHeight = minHeight
        self.maxHeight = maxHeight
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)

        textView.isEditable = editable
        textView.isSelectable = true
        textView.isRichText = false
        textView.allowsUndo = editable
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: 14)
        textView.textColor = .labelColor
        textView.textContainerInset = .zero
        textView.textContainer?.lineFragmentPadding = 0
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false

        height = heightAnchor.constraint(equalToConstant: minHeight)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            height,
        ])
    }

    required init?(coder: NSCoder) { nil }

    var string: String {
        get { textView.string }
        set { textView.string = newValue }
    }

    var textColor: NSColor? {
        get { textView.textColor }
        set { textView.textColor = newValue }
    }

    /// 按当前宽度重算高度。要在宽度定下来（布局过一次）后调用。
    func updateHeight() {
        guard let lm = textView.layoutManager, let tc = textView.textContainer, bounds.width > 0 else { return }
        tc.containerSize = NSSize(width: bounds.width, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        let used = ceil(lm.usedRect(for: tc).height)
        height.constant = min(max(used, minHeight), maxHeight)
    }
}
