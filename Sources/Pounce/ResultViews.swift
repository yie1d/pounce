import AppKit
import PounceCore

/// 图标缓存：文件图标用 NSWorkspace，SF Symbol 用系统图标。
@MainActor
final class IconCache {
    static let shared = IconCache()
    private var cache: [String: NSImage] = [:]

    func image(_ icon: Icon) -> NSImage? {
        let key: String
        switch icon {
        case .file(let p): key = "f:" + p
        case .symbol(let s): key = "s:" + s
        case .image(let p): key = "i:" + p
        case .none: return nil
        }
        if let i = cache[key] { return i }
        var img: NSImage?
        switch icon {
        case .file(let p): img = NSWorkspace.shared.icon(forFile: p)
        case .symbol(let s):
            img = NSImage(systemSymbolName: s, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 18, weight: .regular))
        case .image(let p): img = NSImage(contentsOfFile: p)
        case .none: break
        }
        if let img {
            if cache.count > 2000 { cache.removeAll() }
            cache[key] = img
        }
        return img
    }
}

/// 半透明底色的圆角块。颜色在 updateLayer 里取，深浅色切换时跟着变
class TintBox: NSView {
    var fill: CGFloat = 0 { didSet { needsDisplay = true } }
    var border: CGFloat = 0 { didSet { needsDisplay = true } }
    var radius: CGFloat = 6 { didSet { needsDisplay = true } }
    override var wantsUpdateLayer: Bool { true }
    override init(frame: NSRect) { super.init(frame: frame); wantsLayer = true }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }
    override func updateLayer() {
        layer?.cornerRadius = radius
        layer?.backgroundColor = fill > 0 ? NSColor.labelColor.withAlphaComponent(fill).cgColor : nil
        layer?.borderWidth = border > 0 ? 0.5 : 0
        layer?.borderColor = NSColor.labelColor.withAlphaComponent(border).cgColor
    }
}

final class ResultRowView: NSTableRowView {
    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let r = bounds.insetBy(dx: 6, dy: 1)
        NSColor.labelColor.withAlphaComponent(0.10).setFill()
        NSBezierPath(roundedRect: r, xRadius: 7, yRadius: 7).fill()
    }
    override var isEmphasized: Bool { get { true } set {} }
}

/// 快捷键画成键帽：⌘ ⌥ ⌃ ⇧ 各一个，剩下的合成一个（↩、C、esc）
final class KeycapView: NSStackView {
    override init(frame: NSRect) {
        super.init(frame: frame)
        orientation = .horizontal
        spacing = 3
        alignment = .centerY
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    static func split(_ s: String) -> [String] {
        let mods: Set<Character> = ["⌘", "⌥", "⌃", "⇧"]
        var out: [String] = [], rest = ""
        for c in s where c != " " {
            if mods.contains(c) && rest.isEmpty { out.append(String(c)) } else { rest.append(c) }
        }
        if !rest.isEmpty { out.append(rest) }
        return out
    }

    func set(_ shortcut: String, strong: Bool) {
        arrangedSubviews.forEach { $0.removeFromSuperview() }
        for k in Self.split(shortcut) { addArrangedSubview(Self.cap(k, strong: strong)) }
    }

    static func cap(_ k: String, strong: Bool) -> NSView {
        let l = NSTextField(labelWithString: k)
        l.font = k.count > 1 && k.allSatisfy({ $0.isLetter })
            ? .systemFont(ofSize: 10.5, weight: .medium) : .systemFont(ofSize: 11.5, weight: .medium)
        l.textColor = strong ? .labelColor : .secondaryLabelColor
        l.alignment = .center
        l.translatesAutoresizingMaskIntoConstraints = false
        let box = TintBox()
        box.radius = 5
        box.fill = strong ? 0.14 : 0.08
        box.border = 0.12
        box.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(l)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 19),
            box.widthAnchor.constraint(greaterThanOrEqualToConstant: 19),
            l.centerYAnchor.constraint(equalTo: box.centerYAnchor),
            l.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 5),
            l.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -5),
        ])
        return box
    }
}

final class ResultCellView: NSTableCellView {
    let iconBox = TintBox()                // SF Symbol 图标放进圆角方块；文件图标不放
    let iconView = NSImageView()
    let titleLabel = NSTextField(labelWithString: "")
    let subtitleLabel = NSTextField(labelWithString: "")
    let accessoryLabel = NSTextField(labelWithString: "")
    let keycaps = KeycapView()
    private var iconW: NSLayoutConstraint!
    private var iconH: NSLayoutConstraint!
    private var boxW: NSLayoutConstraint!
    private var titleTop: NSLayoutConstraint!
    private var titleCenter: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        for v in [iconBox, titleLabel, subtitleLabel, accessoryLabel, keycaps] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconBox.addSubview(iconView)
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.contentTintColor = .secondaryLabelColor
        titleLabel.font = .systemFont(ofSize: 15)
        titleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.font = .systemFont(ofSize: 11.5)
        subtitleLabel.textColor = .secondaryLabelColor
        subtitleLabel.lineBreakMode = .byTruncatingMiddle
        accessoryLabel.font = .systemFont(ofSize: 11.5)
        accessoryLabel.textColor = .tertiaryLabelColor
        accessoryLabel.alignment = .right
        for l in [titleLabel, subtitleLabel] { l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        for v in [accessoryLabel, keycaps] as [NSView] { v.setContentCompressionResistancePriority(.required, for: .horizontal); v.setContentHuggingPriority(.required, for: .horizontal) }
        iconW = iconView.widthAnchor.constraint(equalToConstant: 30)
        iconH = iconView.heightAnchor.constraint(equalToConstant: 30)
        boxW = iconBox.widthAnchor.constraint(equalToConstant: 30)
        titleTop = titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7)
        titleCenter = titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        NSLayoutConstraint.activate([
            iconBox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            iconBox.centerYAnchor.constraint(equalTo: centerYAnchor),
            boxW, iconBox.heightAnchor.constraint(equalTo: iconBox.widthAnchor),
            iconView.centerXAnchor.constraint(equalTo: iconBox.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconBox.centerYAnchor),
            iconW, iconH,
            titleLabel.leadingAnchor.constraint(equalTo: iconBox.trailingAnchor, constant: 12),
            titleTop,
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: accessoryLabel.leadingAnchor, constant: -8),
            subtitleLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            subtitleLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),
            subtitleLabel.trailingAnchor.constraint(lessThanOrEqualTo: accessoryLabel.leadingAnchor, constant: -8),
            keycaps.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            keycaps.centerYAnchor.constraint(equalTo: centerYAnchor),
            accessoryLabel.trailingAnchor.constraint(equalTo: keycaps.leadingAnchor, constant: -8),
            accessoryLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    /// compact：操作列表那种矮行，图标小一号
    func setIcon(_ icon: Icon, compact: Bool) {
        iconView.image = IconCache.shared.image(icon)
        if case .symbol = icon {
            let box: CGFloat = compact ? 24 : 30
            boxW.constant = box
            iconW.constant = box * 0.6; iconH.constant = box * 0.6
            iconBox.fill = 0.07
        } else {
            let size: CGFloat = compact ? 24 : 30
            boxW.constant = size
            iconW.constant = size; iconH.constant = size
            iconBox.fill = 0
        }
    }

    func configure(_ item: Item, shortcut: String, accent: Bool, compact: Bool = false) {
        configureText(item, shortcut: shortcut, accent: accent)
        setIcon(item.icon, compact: compact)
        titleLabel.font = .systemFont(ofSize: compact ? 13.5 : 15)
        let centered = item.subtitle.isEmpty
        titleTop.isActive = !centered
        titleCenter.isActive = centered
    }

    private func configureText(_ item: Item, shortcut: String, accent: Bool) {
        let attr = NSMutableAttributedString(string: item.title, attributes: [.font: NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.labelColor])
        if !item.highlights.isEmpty {
            let chars = Array(item.title)
            var utf16Offsets: [Int] = []
            var off = 0
            for c in chars { utf16Offsets.append(off); off += c.utf16.count }
            for h in item.highlights where h < chars.count {
                attr.addAttributes([.font: NSFont.systemFont(ofSize: 15, weight: .semibold), .foregroundColor: NSColor.controlAccentColor],
                                   range: NSRange(location: utf16Offsets[h], length: chars[h].utf16.count))
            }
        }
        if item.kind == .fallback || item.kind == .message {
            attr.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: NSRange(location: 0, length: attr.length))
        }
        titleLabel.attributedStringValue = attr
        subtitleLabel.stringValue = item.subtitle
        subtitleLabel.isHidden = item.subtitle.isEmpty
        accessoryLabel.stringValue = item.accessory
        accessoryLabel.font = .systemFont(ofSize: 11.5)
        keycaps.set(shortcut, strong: accent)
    }
}

/// 输入框左边的面包屑：在对谁操作。比如「📄 15-review…html ›」「📄 xx › 打开方式 ›」「剪贴板 ›」
final class ModeChip: TintBox {
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private var iconW: NSLayoutConstraint!

    override init(frame: NSRect) {
        super.init(frame: frame)
        radius = 7
        fill = 0.08
        for v in [icon, label] as [NSView] { v.translatesAutoresizingMaskIntoConstraints = false; addSubview(v) }
        icon.imageScaling = .scaleProportionallyUpOrDown
        label.font = .systemFont(ofSize: 12.5, weight: .medium)
        label.textColor = .secondaryLabelColor
        label.lineBreakMode = .byTruncatingMiddle
        iconW = icon.widthAnchor.constraint(equalToConstant: 16)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 7),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconW, icon.heightAnchor.constraint(equalToConstant: 16),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("不用 storyboard") }

    /// 名字太长时中间省略，最多约 22 个字
    func set(icon img: NSImage?, parts: [String], hint: String? = nil) {
        icon.image = img
        icon.isHidden = img == nil
        iconW.constant = img == nil ? 0 : 16
        let short = parts.map { $0.count > 22 ? String($0.prefix(11)) + "…" + String($0.suffix(8)) : $0 }
        let text = NSMutableAttributedString(string: (short + [""]).joined(separator: "  ›").trimmingCharacters(in: .whitespaces),
                                             attributes: [.font: label.font!, .foregroundColor: NSColor.secondaryLabelColor])
        // 同名文件夹分得清：灰色小字带上一级
        if let hint, !hint.isEmpty {
            text.append(NSAttributedString(string: "  · " + hint, attributes: [.font: NSFont.systemFont(ofSize: 11.5), .foregroundColor: NSColor.tertiaryLabelColor]))
        }
        label.attributedStringValue = text
    }

    var fittingWidth: CGFloat { (iconW.constant > 0 ? 7 + 16 + 5 : 7 - 5 + 5) + label.intrinsicContentSize.width + 8 }
}
