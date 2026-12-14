import AppKit
import SwiftUI

// 设置页里的列表：AppKit NSTableView，外面包自己的 NSScrollView。
// 不用 SwiftUI List：嵌在分组 Form（本身就是一个滚动视图）里的 List 不会有自己的竖滚动条，
// 滚轮事件交给外层，页面在滚、列表不动（复现记录见提交说明）。

/// 列表的选中行
final class ListSelection: ObservableObject {
    @Published var row: Int?
}

struct ListColumn {
    var title = ""
    /// nil = 占满剩下的宽度（只给最后一列用）
    var width: CGFloat? = nil
    var mono = false
    /// 这一列是勾选框
    var check = false
}

struct ListCell {
    var text = ""
    var icon: NSImage? = nil
    var checked = false
    var dim = false
}

/// 固定高度的列表，底下一条 + − 按钮（系统设置里常见的样式）。行多了在框里滚，不撑高页面。
/// 不在列表里直接改：+ 和双击打开编辑小窗（open）。
struct ListBox: View {
    let count: Int
    var columns: [ListColumn] = [ListColumn()]
    var rows: CGFloat = 5.5
    var rowHeight: CGFloat = 24
    let cell: (_ row: Int, _ column: Int) -> ListCell
    var onCheck: ((_ row: Int, _ column: Int, _ on: Bool) -> Void)? = nil
    /// 双击一行
    var open: ((Int) -> Void)? = nil
    let add: (() -> Void)?
    /// 返回 false 表示这一行不能删（− 变灰）
    var canRemove: (Int) -> Bool = { _ in true }
    let remove: ((Int) -> Void)?
    /// 底栏额外的按钮（如上移、下移），可以读写选中行
    var extra: ((ListSelection) -> AnyView)? = nil
    @StateObject private var sel = ListSelection()

    var body: some View {
        let header: CGFloat = columns.contains { !$0.title.isEmpty } ? 24 : 0
        VStack(spacing: 0) {
            TableRepresentable(count: count, columns: columns, rowHeight: rowHeight, cell: cell, onCheck: onCheck, open: open, sel: sel)
                .frame(height: rows * rowHeight + header + 2)
            if add != nil || remove != nil || extra != nil { bar }
        }
        .onChange(of: count) { _, n in if let r = sel.row, r >= n { sel.row = nil } }
    }

    var bar: some View {
        HStack(spacing: 0) {
            if let add {
                Button(action: add) { Image(systemName: "plus").frame(width: 22, height: 18) }.help("添加")
            }
            if let remove {
                Button {
                    if let r = sel.row, r < count, canRemove(r) { remove(r); sel.row = nil }
                } label: { Image(systemName: "minus").frame(width: 22, height: 18) }
                .help("删除选中的一行")
                .disabled(sel.row.map { $0 >= count || !canRemove($0) } ?? true)
            }
            if let extra { extra(sel) }
            Spacer()
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 3)
    }
}

struct TableRepresentable: NSViewRepresentable {
    let count: Int
    let columns: [ListColumn]
    let rowHeight: CGFloat
    let cell: (Int, Int) -> ListCell
    let onCheck: ((Int, Int, Bool) -> Void)?
    let open: ((Int) -> Void)?
    let sel: ListSelection

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let tv = NSTableView()
        for (i, c) in columns.enumerated() {
            let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("\(i)"))
            col.title = c.title
            if let w = c.width { col.width = w; col.minWidth = 20; col.resizingMask = .userResizingMask }
            else { col.minWidth = 60; col.resizingMask = .autoresizingMask }
            tv.addTableColumn(col)
        }
        tv.columnAutoresizingStyle = .lastColumnOnlyAutoresizingStyle
        tv.headerView = columns.contains { !$0.title.isEmpty } ? NSTableHeaderView() : nil
        tv.rowHeight = rowHeight
        tv.style = .plain
        tv.usesAlternatingRowBackgroundColors = true
        tv.allowsEmptySelection = true
        tv.allowsColumnReordering = false
        tv.dataSource = context.coordinator
        tv.delegate = context.coordinator
        tv.target = context.coordinator
        tv.doubleAction = #selector(Coordinator.doubleClicked(_:))

        let sv = NSScrollView()
        sv.documentView = tv
        sv.hasVerticalScroller = true
        sv.hasHorizontalScroller = false
        sv.autohidesScrollers = true
        sv.borderType = .bezelBorder
        return sv
    }

    func updateNSView(_ sv: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let tv = sv.documentView as? NSTableView else { return }
        tv.reloadData()
        // 选中行跟着 ListSelection 走（删掉一行后它会被清空）
        if let r = sel.row, r < count {
            if tv.selectedRow != r { tv.selectRowIndexes([r], byExtendingSelection: false) }
        } else if tv.selectedRow >= 0 {
            tv.deselectAll(nil)
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var parent: TableRepresentable
        init(_ p: TableRepresentable) { parent = p }

        func numberOfRows(in tableView: NSTableView) -> Int { parent.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let id = tableColumn?.identifier.rawValue, let col = Int(id), parent.columns.indices.contains(col),
                  row < parent.count else { return nil }
            let spec = parent.columns[col]
            let c = parent.cell(row, col)
            if spec.check {
                let b = CheckButton(checkboxWithTitle: c.text, target: self, action: #selector(checked(_:)))
                b.row = row; b.column = col
                b.state = c.checked ? .on : .off
                if spec.mono { b.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) }
                return b
            }
            return Self.textCell(c, mono: spec.mono)
        }

        static func textCell(_ c: ListCell, mono: Bool) -> NSView {
            let v = NSTableCellView()
            let label = NSTextField(labelWithString: c.text)
            label.lineBreakMode = .byTruncatingMiddle
            label.font = mono ? .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular) : .systemFont(ofSize: NSFont.systemFontSize)
            if c.dim { label.textColor = .secondaryLabelColor }
            label.translatesAutoresizingMaskIntoConstraints = false
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            v.addSubview(label)
            v.textField = label
            var cons = [label.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                        label.trailingAnchor.constraint(lessThanOrEqualTo: v.trailingAnchor, constant: -4)]
            if let icon = c.icon {
                let iv = NSImageView(image: icon)
                iv.imageScaling = .scaleProportionallyUpOrDown
                iv.translatesAutoresizingMaskIntoConstraints = false
                v.addSubview(iv)
                v.imageView = iv
                cons += [iv.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4),
                         iv.centerYAnchor.constraint(equalTo: v.centerYAnchor),
                         iv.widthAnchor.constraint(equalToConstant: 16), iv.heightAnchor.constraint(equalToConstant: 16),
                         label.leadingAnchor.constraint(equalTo: iv.trailingAnchor, constant: 6)]
            } else {
                cons.append(label.leadingAnchor.constraint(equalTo: v.leadingAnchor, constant: 4))
            }
            NSLayoutConstraint.activate(cons)
            return v
        }

        func tableViewSelectionDidChange(_ n: Notification) {
            guard let tv = n.object as? NSTableView else { return }
            let r = tv.selectedRow
            let sel = parent.sel
            // 不在 SwiftUI 更新视图的过程中改 @Published
            DispatchQueue.main.async { let v = r >= 0 ? r : nil; if sel.row != v { sel.row = v } }
        }

        @objc func doubleClicked(_ tv: NSTableView) {
            let r = tv.clickedRow
            guard r >= 0, r < parent.count else { return }
            parent.open?(r)
        }

        @objc func checked(_ b: CheckButton) {
            parent.onCheck?(b.row, b.column, b.state == .on)
        }
    }
}

final class CheckButton: NSButton {
    var row = 0
    var column = 0
}
