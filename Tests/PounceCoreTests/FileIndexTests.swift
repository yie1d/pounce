import Foundation
import Testing
@testable import PounceCore

/// 文件索引：扫描规则、类型过滤、存盘、增量。
@Suite(.serialized)
final class FileIndexTests {
    var root = ""
    var data = ""
    let fm = FileManager.default

    init() {
        let base = NSTemporaryDirectory() + "sou-files-test-" + UUID().uuidString
        root = (base + "/home" as NSString).resolvingSymlinksInPath
        data = base + "/data"
        try? fm.createDirectory(atPath: root, withIntermediateDirectories: true)
        root = (root as NSString).resolvingSymlinksInPath
        try? fm.createDirectory(atPath: data, withIntermediateDirectories: true)
        setenv("POUNCE_DATA_DIR", data, 1)
    }

    deinit {
        try? fm.removeItem(atPath: (root as NSString).deletingLastPathComponent)
        unsetenv("POUNCE_DATA_DIR")
    }

    func mk(_ rel: String, _ content: String = "x") {
        let p = root + "/" + rel
        try? fm.createDirectory(atPath: (p as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        fm.createFile(atPath: p, contents: Data(content.utf8))
    }
    func mkdir(_ rel: String) { try? fm.createDirectory(atPath: root + "/" + rel, withIntermediateDirectories: true) }

    func config() -> Config {
        var c = Config()
        c.fileRoots = [root]
        c.fileSkip = [root + "/skipme"]
        c.repoRoots = [root]
        return c
    }

    func paths(_ s: FileStore) -> [String: UInt8] {
        var out: [String: UInt8] = [:]
        for i in 0..<s.count where !s.isDeleted(i) { out[s.path(i)] = s.flags[i] }
        return out
    }

    // MARK: 扫描规则

    @Test func testScanRules() throws {
        mk("a.txt")
        mk(".hidden/inner.txt")
        mk("node_modules/pkg/index.js")
        mk("target/debug/out.bin")
        mk("Foo.app/Contents/Info.plist")
        mk("real/r.txt")
        try fm.createSymbolicLink(atPath: root + "/link", withDestinationPath: root + "/real")
        mk("repoA/.git/HEAD", "ref: refs/heads/main\n")
        mk("gitdirs/b/HEAD", "ref: refs/heads/feat/x\n")
        mk("repoB/.git", "gitdir: ../gitdirs/b\n")
        mk("skipme/s.txt")
        mk(".DS_Store")
        mk("cafe\u{0301}.txt")   // NFD 名字

        let s = FileScanner.scanRoots(FileScanRules(config: config()))
        let p = paths(s)
        let r = root
        #expect(p[r + "/a.txt"] != nil)
        eq(p[r + "/.hidden/inner.txt"].map { $0 & FileFlag.hidden != 0 }, true, "隐藏目录里的也标隐藏")
        #expect(p[r + "/node_modules"] != nil, Comment(rawValue: "依赖目录记本身"))
        #expect(p[r + "/node_modules/pkg"] == nil, Comment(rawValue: "依赖目录不下探"))
        #expect(p[r + "/target/debug/out.bin"] != nil, Comment(rawValue: "target 里的文件要收"))
        eq(p[r + "/Foo.app"].map { $0 & FileFlag.package != 0 }, true)
        #expect(p[r + "/Foo.app/Contents"] == nil, Comment(rawValue: ".app 只记包"))
        eq(p[r + "/link"].map { $0 & FileFlag.link != 0 }, true)
        #expect(p[r + "/link/r.txt"] == nil, Comment(rawValue: "不跟符号链接"))
        #expect(p[r + "/real/r.txt"] != nil)
        eq(p[r + "/repoA"].map { $0 & FileFlag.repo != 0 }, true)
        eq(p[r + "/repoB"].map { $0 & FileFlag.repo != 0 }, true, "worktree 的 .git 是文件")
        eq(p[r + "/gitdirs"].map { $0 & FileFlag.repo != 0 }, false)
        #expect(p[r + "/skipme"] == nil, Comment(rawValue: "skip 的目录不进也不记"))
        #expect(p[r + "/.DS_Store"] == nil)
        #expect(p[r + "/caf\u{00E9}.txt"] != nil, Comment(rawValue: "名字转 NFC"))
        eq(GitHead.branch(repo: r + "/repoA"), "main")
        eq(GitHead.branch(repo: r + "/repoB"), "feat/x")
        // parent < 下标
        for i in 0..<s.count where s.parent[i] != FileStore.none { lt(Int(s.parent[i]), i) }
    }

    @Test func testHiddenOff() {
        mk(".hidden/inner.txt"); mk("b.txt")
        var c = config(); c.indexHidden = false
        let p = paths(FileScanner.scanRoots(FileScanRules(config: c)))
        #expect(p[root + "/.hidden"] == nil)
        #expect(p[root + "/b.txt"] != nil)
    }

    // MARK: 搜索和类型过滤

    func makeProvider(_ c: Config) -> FilesProvider {
        let idx = FileIndex(config: c)
        _ = idx.startSync(watch: false)
        let fp = FilesProvider(index: idx)
        fp.reload(config: c)
        idx.waitIdle()
        return fp
    }

    func search(_ fp: FilesProvider, _ c: Config, _ raw: String) -> [Item] {
        fp.search(QueryParser.parse(raw, config: c), limit: 50, cancel: CancelToken())
    }

    @Test func testTypeFilter() {
        mk("photo.png"); mk("photo.txt"); mk("Photo Album.jpg"); mk("photos/readme.md"); mk(".env"); mk("doc.md")
        var c = config()
        c.types["pic"] = ["png"]
        let fp = makeProvider(c)
        let titles = { (q: String) in Set(self.search(fp, c, q).map(\.title)) }
        eq(titles("fd photo :img"), ["photo.png", "Photo Album.jpg"])
        eq(titles("fd photo :image"), ["photo.png", "Photo Album.jpg"], "别名")
        eq(titles("fd photo :dir"), ["photos"])
        eq(titles("fd :dir photo"), ["photos"], "冒号写在哪都行")
        eq(titles("fd photo .txt"), ["photo.txt"])
        eq(titles("fd photo :pic"), ["photo.png"], "配置里的类型组，同名时不被别名顶掉")
        eq(titles("fd photo .dir"), [], ".dir 只当扩展名")
        // 提示：没打完的 :i 不过滤，给提示
        let hq = QueryParser.parse("fd photo :i", config: c)
        eq(hq.typeHint, ":i"); eq(hq.types, [])
        let hints = TypeHintProvider(file: NSTemporaryDirectory() + "pounce-hint-\(UUID().uuidString).json")
        hints.reload(config: c)
        eq(hints.search(hq, limit: 10, cancel: CancelToken()).map(\.title), [":img"])
        eq(hints.search(QueryParser.parse("fd :", config: c), limit: 20, cancel: CancelToken()).first?.title, ":dir")
        eq(QueryParser.parse("fd photo :img", config: c).typeHint, nil, "打全了不提示")
        hints.noteExtensions(["pdf", "png"])
        eq(hints.search(QueryParser.parse("fd x .p", config: c), limit: 10, cancel: CancelToken()).map(\.title), [".pdf", ".png"])
        #expect(titles("fd .env").contains(".env"), Comment(rawValue: "第一个词不当类型"))
        #expect(titles("fd p").isEmpty, Comment(rawValue: "单个字符不出结果"))
        let folder = search(fp, c, "fd photos").first
        eq(folder?.kind, .folder)
        eq(folder?.subtitle, Paths.shorten(root))
        eq(search(fp, c, "fd photo.png").first?.highlights, Array(0..<9))
    }

    @Test func testRepoFirstAndMultiTerm() {
        mk("project/a.txt")
        mk("projrepo/.git/HEAD", "ref: refs/heads/dev\n")
        mk("work/review/notes.html")
        mk("work/15-review-proposal.html")
        let c = config()
        let fp = makeProvider(c)
        let r = search(fp, c, "fd proj")
        eq(r.first?.title, "projrepo")
        eq(r.first?.kind, .repo)
        #expect(r.first?.subtitle.contains("dev") ?? false, Comment(rawValue: "副标题带分支"))
        // 多个词：其余词可以命中路径；都命中名字的排前面
        let m = search(fp, c, "fd review html").map(\.title)
        eq(m.first, "15-review-proposal.html")
        #expect(m.contains("notes.html"))
    }

    @Test func testScope() {
        mk("work/myapp/main.py"); mk("work/myapp/src/util.py"); mk("work/myapp/src/app.rs")
        mk("wt/myapp/other.py")                       // 同名的第二个
        mk("work/myapp-flow/flow.py")                 // 名字里带，但不完全一样
        mk("work/main.py")                                // 不在范围里
        mk("my dir/sub/x.py")                             // 路径里有空格
        mk("work/myapp/automation/a.py"); mk("wt/myapp/automation/b.py"); mk("work/other/automation/c.py")
        let c = config()
        let fp = makeProvider(c)
        let titles = { (q: String) in Set(self.search(fp, c, q).map(\.title)) }
        eq(titles("fd myapp/ .py"), ["main.py", "util.py", "other.py", "a.py", "b.py"], "同名的都搜，名字只是带的不算")
        eq(search(fp, c, "fd myapp/ main").first?.title, "main.py")
        #expect(!titles("fd myapp/ main").contains("flow.py"))
        eq(titles("fd myapp/src/ .py"), ["util.py"], "多段要对上上级")
        eq(search(fp, c, "fd work/myapp/").map(\.title), ["automation", "src", "main.py"], "只写文件夹：列这一层，文件夹在前")
        eq(Set(search(fp, c, "fd myapp/").map(\.title)), ["myapp"], "对上好几个：列这几个文件夹")
        eq(titles("fd " + Paths.shorten(root) + "/wt/myapp/ .py"), ["other.py", "b.py"], "完整路径只搜这一个")
        eq(titles("fd " + Paths.shorten(root) + "/my dir/ .py"), ["x.py"], "路径里有空格")
        eq(titles("fd flow/ .py"), ["flow.py"], "没有完全一样的才退到名字里带")
        eq(search(fp, c, "fd nope/ .py").first?.kind, .message)
        eq(fp.scopeCounts(["myapp/", "src/"]), [2, 1])
        // Tab 进的文件夹标签：完整路径打头，后面的范围只认它里面的
        let fp2 = fp
        var q2 = QueryParser.parse("fd automation/ .py", config: c)
        q2.scopes.insert(root + "/work/myapp/", at: 0)
        eq(Set(fp2.search(q2, limit: 50, cancel: CancelToken()).map(\.title)), ["a.py"])
        eq(fp2.scopeCounts(q2.scopes), [1, 1], "后面的词只数前面范围里的")
        q2.scopes = [root + "/work/myapp/", "nope/"]
        eq(fp2.search(q2, limit: 50, cancel: CancelToken()).first?.title, "这里面没有叫「nope」的文件夹")
        let q = QueryParser.parse("fd myapp/ .py", config: c)
        eq(q.scopes, ["myapp/"]); eq(q.types, ["py"]); eq(q.terms, [])
        // 路径带名字：在最后一个 / 切开
        let p1 = QueryParser.parse("fd ~/a b/c/18- .html", config: c)
        eq(p1.scopes, ["~/a b/c/"]); eq(p1.terms, ["18-"]); eq(p1.types, ["html"])
        let p2 = QueryParser.parse("fd myapp/src/.env", config: c)
        eq(p2.scopes, ["myapp/src/"]); eq(p2.terms, [".env"]); eq(p2.types, [], "切出来的名字不当类型")
        let p3 = QueryParser.parse("fd ~/a/ app/ .py", config: c)
        eq(p3.scopes, ["~/a/", "app/"], "以 / 结尾的完整路径不往后拼")
        eq(titles("fd " + Paths.shorten(root) + "/work/myapp/src/ut"), ["util.py"])
        eq(titles("fd " + Paths.shorten(root) + "/my dir/sub/x"), ["x.py"], "路径里有空格，后面还带名字")
        eq(titles("fd myapp/src/ut"), ["util.py"], "相对的固定路径")
        eq(titles("fd work/myap"), ["myapp", "myapp-flow"], "固定路径只找直接下一层，不往里找")
        eq(search(fp, c, "fd flow/f").first?.kind, .message, "固定路径的文件夹名要完全一样，不退到名字里带")
    }

    @Test func testScopeDirectChildFirst() {
        mk("home_dir/proj/app/app/a.txt")
        mk("home_dir/proj/app/app/.git/HEAD", "ref: refs/heads/main\n")   // 里面那个是仓库
        mk("home_dir/proj/app/b.txt")
        let c = config()
        let fp = makeProvider(c)
        let r = search(fp, c, "fd proj/app")
        eq(r.map(\.path), [root + "/home_dir/proj/app"], "proj/app 连写是固定路径：只要 proj 下面直接的那个 app")
        // 分开写的范围（proj/ app）照旧，仓库排前面
        eq(search(fp, c, "fd proj/ app").first?.path, root + "/home_dir/proj/app/app")
    }

    @Test func testHiddenSinks() {
        mk("proj/.stash/notes.md"); mk("proj/notes.md"); mk("proj/.notes.md"); mk(".snap/proj/x.txt")
        let c = config()
        let fp = makeProvider(c)
        let r = search(fp, c, "fd notes").map(\.path)
        eq(r.first, root + "/proj/notes.md", "正常的排第一")
        eq(Set(r.dropFirst()), [root + "/proj/.stash/notes.md", root + "/proj/.notes.md"], "隐藏的在后面")
        eq(search(fp, c, "fd .notes").first?.path, root + "/proj/.notes.md", "打 . 开头时不往后排")
        eq(search(fp, c, "fd .stash/ notes").first?.path, root + "/proj/.stash/notes.md", "范围是隐藏文件夹时不往后排")
        eq(search(fp, c, "fd proj/").map(\.title), ["notes.md", ".stash", ".notes.md"], "列这一层：隐藏的在最后")
        eq(fp.scopeCounts(["proj/"]), [1], "有正常的同名文件夹时不要隐藏的副本")
    }

    @Test func testFuzzyAfterSubstring() {
        mk("abcdef.txt"); mk("a-b-c.txt")
        let c = config()
        let fp = makeProvider(c)
        let r = search(fp, c, "fd abc").map(\.title)
        eq(r, ["abcdef.txt", "a-b-c.txt"], "子串在前，模糊在后")
    }

    // MARK: 存盘

    @Test func testSnapshotRoundTrip() {
        mk("x/y/z.txt"); mk("w.md")
        let c = config()
        let a = FileIndex(config: c)
        let i1 = a.startSync(watch: false)
        #expect(!(i1.fromSnapshot))
        #expect(fm.fileExists(atPath: a.snapshotPath))
        let b = FileIndex(config: c)
        let i2 = b.startSync(watch: false)
        #expect(i2.fromSnapshot, Comment(rawValue: i2.reason))
        eq(Set(a.allPaths()), Set(b.allPaths()))
        #expect(b.contains(path: root + "/x/y/z.txt"))
        // 规则变了不用旧快照
        var c2 = c; c2.recordOnly.append("x")
        let i3 = FileIndex(config: c2).startSync(watch: false)
        #expect(!(i3.fromSnapshot))
    }

    // MARK: 增量

    @Test func testIncremental() {
        mk("keep.txt"); mk("old/inner.txt"); mk("node_modules/a.js")
        let c = config()
        let idx = FileIndex(config: c)
        _ = idx.startSync(watch: false)
        func ev(_ p: String, _ flags: UInt32 = 0x100) -> FileWatcher.Event { FileWatcher.Event(path: root + "/" + p, flags: flags, id: 1) }
        // 新文件、新目录（子树一起收）
        mk("new.txt"); mk("newdir/sub/deep.txt"); mk("node_modules/b.js")
        idx.writer.sync { idx.handle([ev("new.txt"), ev("newdir/sub/deep.txt"), ev("node_modules/b.js")]) }
        #expect(idx.contains(path: root + "/new.txt"))
        #expect(idx.contains(path: root + "/newdir/sub/deep.txt"))
        #expect(!(idx.contains(path: root + "/node_modules/b.js")), Comment(rawValue: "依赖目录里的改动不管"))
        // 改名目录：旧的连子树删掉，新的扫进来
        try? fm.moveItem(atPath: root + "/old", toPath: root + "/renamed")
        idx.writer.sync { idx.handle([ev("old", 0x800), ev("renamed", 0x800)]) }
        #expect(!(idx.contains(path: root + "/old")))
        #expect(!(idx.contains(path: root + "/old/inner.txt")))
        #expect(idx.contains(path: root + "/renamed/inner.txt"))
        // 事件只当提示：重复事件、文件还在的删除事件都不出错
        idx.writer.sync { idx.handle([ev("keep.txt", 0x200), ev("keep.txt", 0x200)]) }
        #expect(idx.contains(path: root + "/keep.txt"))
        // 删除
        try? fm.removeItem(atPath: root + "/newdir")
        idx.writer.sync { idx.handle([ev("newdir", 0x200)]) }
        #expect(!(idx.contains(path: root + "/newdir/sub/deep.txt")))
        // 子目录要求重扫
        mk("renamed/more.txt")
        idx.writer.sync { idx.handle([ev("renamed", 0x1)]) }
        #expect(idx.contains(path: root + "/renamed/more.txt"))
        eq(idx.allPaths().filter { $0.hasSuffix("/renamed/inner.txt") }.count, 1, "重扫不留重复")
    }

    @Test func testExclude() {
        mk("big/a.txt"); mk("small.txt")
        let idx = FileIndex(config: config())
        _ = idx.startSync(watch: false)
        idx.exclude(path: root + "/big")
        idx.waitIdle()
        #expect(!(idx.contains(path: root + "/big/a.txt")))
        eq(FileIndex.loadExcludes(), [root + "/big"])
        // 重扫时也不收
        idx.rescan(); idx.waitIdle()
        #expect(!(idx.contains(path: root + "/big")))
        #expect(idx.contains(path: root + "/small.txt"))
    }
}

private func eq<T: Equatable>(_ a: T, _ b: T, _ msg: String = "", sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(a == b, Comment(rawValue: msg), sourceLocation: sourceLocation)
}

private func lt<T: Comparable>(_ a: T, _ b: T, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(a < b, sourceLocation: sourceLocation)
}
