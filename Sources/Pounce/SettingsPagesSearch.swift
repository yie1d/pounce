import AppKit
import SwiftUI
import PounceCore

// 设置页：应用、文件、条目

/// 文件夹列表：+ 选一个加进去，双击一行重新选，− 删掉
struct FolderList: View {
    @ObservedObject var model: SettingsModel
    let key: WritableKeyPath<Config, [String]>

    var body: some View {
        let items = model.config[keyPath: key]
        ListBox(count: items.count, cell: { i, _ in ListCell(text: Paths.shorten(items[i]), icon: Icons.file(items[i])) },
                open: { i in
                    guard let d = SettingsUI.chooseFolder() else { return }
                    model.update { c in if c[keyPath: key].indices.contains(i), !c[keyPath: key].contains(d) { c[keyPath: key][i] = d } }
                },
                add: { if let d = SettingsUI.chooseFolder() { model.update { c in if !c[keyPath: key].contains(d) { c[keyPath: key].append(d) } } } },
                remove: { i in model.update { c in if c[keyPath: key].indices.contains(i) { c[keyPath: key].remove(at: i) } } })
    }
}

struct AppsPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        let names = model.config.aliases.keys.sorted()
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("apps"))
            } footer: {
                Text("不用开头词，直接打字就搜 app。").font(.caption).foregroundStyle(.secondary)
            }
            Section("搜这些文件夹") { FolderList(model: model, key: \.appDirs) }
            Section {
                ListBox(count: names.count, columns: [ListColumn(title: "别名", width: 120, mono: true), ListColumn(title: "打开")],
                        cell: { i, col in
                            let id = model.config.aliases[names[i]] ?? ""
                            if col == 0 { return ListCell(text: names[i]) }
                            return ListCell(text: Self.targetName(id), icon: id.hasPrefix("app:") ? Icons.file(String(id.dropFirst(4))) : nil)
                        },
                        open: { i in editAlias(names[i]) },
                        add: { editAlias(nil) },
                        remove: { i in
                            guard names.indices.contains(i) else { return }
                            model.update { $0.aliases[names[i]] = nil }
                        })
            } header: {
                Text("别名")
            } footer: {
                Text("双击一行修改。也可以在主面板选中一项按 ⌥⌘A。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    static func targetName(_ id: String) -> String {
        if id.hasPrefix("app:") { return SettingsUI.appName(path: String(id.dropFirst(4))) }
        return id
    }

    /// name 为 nil 是新加
    func editAlias(_ name: String?) {
        let id = name.flatMap { model.config.aliases[$0] } ?? ""
        // 指向的不是 app（如主面板给文件起的别名）时原样带进小窗；只改名字时目标不变
        let target = id.hasPrefix("app:") ? String(id.dropFirst(4)) : id
        SettingsUI.sheet { close in
            AliasSheet(name: name, target: target.isEmpty ? nil : target, taken: Set(model.config.aliases.keys), save: { n, path in
                let newID = path == id ? id : "app:" + path
                model.update { c in
                    if let name { c.aliases[name] = nil }
                    c.aliases[n] = newID
                }
            }, close: close)
        }
    }
}

struct FilesPage: View {
    @ObservedObject var model: SettingsModel

    /// 不在这里列出的类型词：dir 是文件夹；text/url/file 是剪贴板用的
    static let builtinTypes: Set<String> = ["dir", "text", "url", "file"]
    static let defaultDeps = Config().recordOnly

    var body: some View {
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("files"))
                LabeledContent("开头词") {
                    CommitField(title: "", value: model.config.filesPrefix, width: 80, validate: CommitField.prefixRule) { s in model.update { $0.filesPrefix = s } }
                }
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let st = Features.shared.files.stats()
                    LabeledContent("索引") {
                        HStack {
                            Text(st.scanning ? "正在扫描…" : "\(st.files) 个文件，占 \(Self.bytes(st.bytes))")
                                .foregroundStyle(.secondary)
                            Button("重建索引") { Features.shared.files.reindex() }.disabled(st.scanning)
                        }
                    }
                }
            }
            Section("搜哪些文件夹") { FolderList(model: model, key: \.fileRoots) }
            Section("不进哪些文件夹") { FolderList(model: model, key: \.fileSkip) }
            dependencySection
            Section {
                Toggle("收隐藏文件夹（排名靠后一点）", isOn: model.binding(\.indexHidden))
                Toggle("按 .gitignore 跳过", isOn: model.binding(\.useGitignore))
            }
            typesSection
        }
    }

    /// 依赖目录：默认那几个 + 自己加的，每个一行勾选框
    var dependencySection: some View {
        let names = Self.defaultDeps + model.config.recordOnly.filter { !Self.defaultDeps.contains($0) }
        return Section {
            ListBox(count: names.count, columns: [ListColumn(mono: true, check: true)],
                    cell: { i, _ in ListCell(text: names[i], checked: model.config.recordOnly.contains(names[i])) },
                    onCheck: { i, _, on in
                        guard names.indices.contains(i) else { return }
                        let n = names[i]
                        model.update { c in
                            c.recordOnly.removeAll { $0 == n }
                            if on { c.recordOnly.append(n) }
                        }
                    },
                    add: {
                        SettingsUI.sheet { close in
                            TextSheet(title: "添加依赖目录", fields: [.init(label: "名字", prompt: "如 build")], isNew: true, validate: { v in
                                if v[0].isEmpty { return "名字不能为空" }
                                if v[0].contains("/") { return "只写名字，不写路径" }
                                return names.contains(v[0]) ? "「\(v[0])」已经有了" : nil
                            }, save: { v in model.update { if !$0.recordOnly.contains(v[0]) { $0.recordOnly.append(v[0]) } } }, close: close)
                        }
                    },
                    canRemove: { names.indices.contains($0) && !Self.defaultDeps.contains(names[$0]) },
                    remove: { i in
                        guard names.indices.contains(i) else { return }
                        model.update { c in c.recordOnly.removeAll { $0 == names[i] } }
                    })
        } header: {
            Text("依赖目录")
        } footer: {
            Text("勾上 = 只收文件夹本身，不收里面的文件；不勾 = 里面的文件也收。默认那几个不能删，只能不勾。").font(.caption).foregroundStyle(.secondary)
        }
    }

    var typesSection: some View {
        let names = model.config.types.keys.filter { !Self.builtinTypes.contains($0) }.sorted()
        return Section {
            ListBox(count: names.count, columns: [ListColumn(title: "类型词", width: 90, mono: true), ListColumn(title: "扩展名")],
                    cell: { i, col in
                        col == 0 ? ListCell(text: ":" + names[i]) : ListCell(text: (model.config.types[names[i]] ?? []).joined(separator: ", "))
                    },
                    open: { i in editType(names[i]) },
                    add: { editType(nil) },
                    canRemove: { names.indices.contains($0) && Config().types[names[$0]] == nil },
                    remove: { i in
                        guard names.indices.contains(i) else { return }
                        model.update { $0.types[names[i]] = nil }
                    })
        } header: {
            Text("类型词")
        } footer: {
            Text("\(model.config.filesPrefix) 后面打 :img 这样的词只看这类文件，:dir 只看文件夹；.pdf 这种点开头的只当扩展名。双击一行改扩展名；默认的类型词不能删。").font(.caption).foregroundStyle(.secondary)
        }
    }

    /// name 为 nil 是新加
    func editType(_ name: String?) {
        let exts = name.flatMap { model.config.types[$0] }?.joined(separator: ", ") ?? ""
        SettingsUI.sheet { close in
            TextSheet(title: name == nil ? "添加类型词" : "编辑类型词「:\(name!)」", note: "\(model.config.filesPrefix) 后面打 :类型词 只看这些扩展名。",
                      fields: [.init(label: "类型词", prompt: "如 font", value: name ?? "", locked: name != nil),
                               .init(label: "扩展名", prompt: "逗号隔开，如 ttf, otf", value: exts)],
                      isNew: name == nil, validate: { v in
                          let t = Self.typeWord(v[0])
                          if t.isEmpty || t.contains(" ") { return "类型词不能为空、不能有空格" }
                          if name == nil && (Self.builtinTypes.contains(t) || model.config.types[t] != nil) { return "「\(t)」已经有了" }
                          return Self.exts(v[1]).isEmpty ? "至少写一个扩展名" : nil
                      }, save: { v in model.update { $0.types[Self.typeWord(v[0])] = Self.exts(v[1]) } }, close: close)
        }
    }

    static func typeWord(_ s: String) -> String { s.trimmingCharacters(in: CharacterSet(charactersIn: ".: ")).lowercased() }

    static func bytes(_ n: Int) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .memory
        f.allowsNonnumericFormatting = false   // 0 显示成「0 KB」而不是「Zero KB」
        return f.string(fromByteCount: Int64(n))
    }

    static func exts(_ s: String) -> [String] {
        s.split(whereSeparator: { $0 == "," || $0 == " " || $0 == "，" })
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".: ")).lowercased() }
            .filter { !$0.isEmpty }
    }
}

struct EntriesPage: View {
    @ObservedObject var model: SettingsModel

    var body: some View {
        Form {
            Section {
                Toggle("启用", isOn: model.enabled("entries"))
                LabeledContent("开头词") {
                    CommitField(title: "", value: model.config.entriesPrefix, width: 80, validate: CommitField.prefixRule) { s in model.update { $0.entriesPrefix = s } }
                }
            }
            Section {
                LabeledContent("条目文件") {
                    Text(Paths.shorten(Paths.entriesFile)).textSelection(.enabled).foregroundStyle(.secondary)
                }
                HStack {
                    Button("编辑", action: openFile)
                    Button("在访达显示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: Paths.entriesFile)]) }
                }
                TimelineView(.periodic(from: .now, by: 2)) { _ in
                    if let err = Self.checkFile() {
                        Label(err, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red)
                    } else {
                        Label("格式没问题", systemImage: "checkmark.circle").foregroundStyle(.secondary)
                    }
                }
            } footer: {
                Text("存盘马上生效。也可以在面板里打 j add 路径 值。").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    /// 编辑条目文件：交给 ActionRunner.editFile（没有文件先按模板建一个，再用默认应用打开）
    func openFile() {
        if let panel = Features.shared.panel {
            panel.runner.editFile(Paths.entriesFile, template: Features.entriesTemplate)
        } else {
            NSWorkspace.shared.open(URL(fileURLWithPath: Paths.entriesFile))
        }
    }

    /// 条目文件的格式错误；没有文件或没问题返回 nil
    static func checkFile() -> String? {
        guard FileManager.default.fileExists(atPath: Paths.entriesFile) else { return nil }
        do { _ = try JSONC.load(Paths.entriesFile); return nil } catch { return "\(error)" }
    }
}
