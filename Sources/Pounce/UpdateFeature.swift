import AppKit
import SwiftUI
import Security
import PounceCore

/// 自动更新（照 Sparkle 的流程，自己做，不加依赖）：
/// 检查 -> 有新版弹更新窗口 -> 下载（进度条，可取消）-> 核对签名 -> 「已下载好」等你点 -> 替换、重开 -> 提示「已更新到 x」。
/// 不用苹果开发者账号：更新包是 Pounce 自己下载的，系统不打「来自网络」的标记，不用再跑 xattr；
/// 新旧版本是同一张证书签的，辅助功能、屏幕录制这些权限不丢。
@MainActor
final class UpdateFeature: NSObject, NSWindowDelegate {
    static let latestPage = URL(string: "https://github.com/yie1d/pounce/releases/latest")!
    static let latestAPI = URL(string: "https://api.github.com/repos/yie1d/pounce/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/yie1d/pounce/releases")!
    /// 只认这张证书签的包（「yie1d Local Code Signing」的 SHA-1）
    static let requirement = #"identifier "com.yie1d.pounce" and certificate leaf = H"9E3D40FE137FFC3F1DE31A9450BABB8B47029294""#

    let model = UpdateModel()
    /// 有了「稍后提醒」的新版本：菜单里的「检查更新…」变成「有新版本 x…」
    var onPendingChange: (() -> Void)?
    private(set) var pending: Release? { didSet { onPendingChange?() } }

    private var window: NSWindow?
    private var timer: Timer?
    private var downloadTask: URLSessionDownloadTask?
    private var session: URLSession?

    private enum Key {
        static let skipped = "update.skippedVersion", lastCheck = "update.lastCheck", auto = "update.autoCheck"
        static let justInstalled = "update.justInstalled", justInstalledNotes = "update.justInstalledNotes"
    }

    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var buildNumber: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    var autoCheck: Bool {
        get { UserDefaults.standard.object(forKey: Key.auto) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: Key.auto); model.objectWillChange.send() }
    }

    var lastCheck: Date? {
        let t = UserDefaults.standard.double(forKey: Key.lastCheck)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }

    // MARK: 启动

    func start() {
        model.owner = self
        // 刚更新完重开：说一声
        if let v = UserDefaults.standard.string(forKey: Key.justInstalled) {
            UserDefaults.standard.removeObject(forKey: Key.justInstalled)
            let notes = UserDefaults.standard.string(forKey: Key.justInstalledNotes) ?? ""
            UserDefaults.standard.removeObject(forKey: Key.justInstalledNotes)
            if v == currentVersion {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                    self?.show(.installed(Release(version: v, notes: notes, zipURL: Self.releasesPage)))
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.checkIfDue() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
    }

    private func checkIfDue() {
        guard autoCheck, !model.busy else { return }
        if let l = lastCheck, Date().timeIntervalSince(l) < 23 * 3600 { return }
        check(manual: false)
    }

    // MARK: 检查

    /// manual：用户点的。马上出窗口显示「正在检查」；没新版也要说。后台检查只在有新版时出窗口
    func check(manual: Bool) {
        if model.busy { if manual { bringToFront() }; return }
        if manual, let p = pending { show(.available(p)); return }
        if manual { show(.checking) }
        model.busy = true
        Task { @MainActor in
            defer { model.busy = false }
            do {
                // 版本号看 releases/latest 跳到哪个 tag（不走 API：没登录每小时只给 60 次，共享出口 IP 很快用完）
                var req = URLRequest(url: Self.latestPage, timeoutInterval: 15)
                req.httpMethod = "HEAD"
                let (_, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let url = resp.url, var r = Release.fromLatestPage(url) else {
                    throw Fail("GitHub 上没找到可用的版本")
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Key.lastCheck)
                model.objectWillChange.send()
                guard Release.isNewer(r.version, than: currentVersion) else {
                    pending = nil
                    if manual { show(.upToDate) }
                    return
                }
                if !manual, UserDefaults.standard.string(forKey: Key.skipped) == r.version { return }
                r.notes = await Self.notes(for: r.version)
                show(.available(r))
            } catch {
                if manual { show(.failed(message(error), nil)) }
            }
        }
    }

    /// 更新说明走 API，拿不到（被限次数、断网）就不显示，不影响更新
    static func notes(for version: String) async -> String {
        var req = URLRequest(url: latestAPI, timeoutInterval: 8)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200, let r = Release.parse(data), r.version == version else { return "" }
        return r.notes
    }

    // MARK: 窗口里的按钮

    func remindLater(_ r: Release) { pending = r; closeWindow() }

    func skip(_ r: Release) {
        UserDefaults.standard.set(r.version, forKey: Key.skipped)
        pending = nil
        closeWindow()
    }

    func download(_ r: Release) {
        let dest = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: dest.deletingLastPathComponent().path) else {
            show(.failed("没有权限改 \(dest.deletingLastPathComponent().path)，请到下载页手动替换。", r)); return
        }
        model.busy = true
        show(.downloading(r, 0, 0))
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("pounce-update-\(UUID().uuidString)")
        let delegate = DownloadDelegate()
        delegate.progress = { [weak self] got, total in
            Task { @MainActor in
                guard let self, case .downloading = self.model.phase else { return }
                self.model.phase = .downloading(r, got, total)
            }
        }
        delegate.finished = { [weak self] result in
            Task { @MainActor in self?.downloaded(result, r, work) }
        }
        do { try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true) } catch {
            model.busy = false; show(.failed(message(error), r)); return
        }
        delegate.saveTo = work.appendingPathComponent("Pounce.zip")
        let s = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        session = s
        let t = s.downloadTask(with: r.zipURL)
        downloadTask = t
        t.resume()
    }

    func cancelDownload() {
        downloadTask?.cancel()
        downloadTask = nil
        session?.invalidateAndCancel()
        session = nil
        model.busy = false
        if case .downloading(let r, _, _) = model.phase { show(.available(r)) }
    }

    private func downloaded(_ result: Result<URL, Error>, _ r: Release, _ work: URL) {
        session?.finishTasksAndInvalidate()
        session = nil
        downloadTask = nil
        guard case .downloading = model.phase else { return }      // 已经取消了
        switch result {
        case .failure(let e):
            model.busy = false
            if (e as NSError).code != NSURLErrorCancelled { show(.failed("下载失败：\(message(e))", r)) }
        case .success(let zip):
            model.phase = .verifying(r)
            Task { @MainActor in
                defer { model.busy = false }
                do {
                    try await run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
                    let app = work.appendingPathComponent("Pounce.app")
                    guard FileManager.default.fileExists(atPath: app.path) else { throw Fail("安装包里没有 Pounce.app") }
                    try Self.verify(app)
                    pending = nil
                    show(.ready(r, app))
                } catch {
                    show(.failed(message(error), r))
                }
            }
        }
    }

    /// 签名得完整，而且是作者那张证书签的；不然不装
    static func verify(_ app: URL) throws {
        var code: SecStaticCode?
        var req: SecRequirement?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(requirement as CFString, [], &req) == errSecSuccess, let req else {
            throw Fail("读不了新版本的签名")
        }
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSStrictValidate | kSecCSCheckNestedCode)
        let status = SecStaticCodeCheckValidity(code, flags, req)
        guard status == errSecSuccess else { throw Fail("新版本的签名对不上（\(status)），没有安装") }
    }

    /// 写一段小脚本：等 Pounce 退出，旧的挪走、新的放进去、重新打开；放不进去就把旧的挪回来
    func installAndRelaunch(_ r: Release, _ app: URL) {
        let dest = Bundle.main.bundleURL
        let backup = app.deletingLastPathComponent().appendingPathComponent("Pounce-old.app")
        let q = { (s: String) in "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let script = """
        while kill -0 \(ProcessInfo.processInfo.processIdentifier) 2>/dev/null; do sleep 0.2; done
        if mv \(q(dest.path)) \(q(backup.path)) && mv \(q(app.path)) \(q(dest.path)); then
          rm -rf \(q(backup.path))
        else
          [ -d \(q(backup.path)) ] && [ ! -d \(q(dest.path)) ] && mv \(q(backup.path)) \(q(dest.path))
        fi
        open \(q(dest.path))
        """
        UserDefaults.standard.set(r.version, forKey: Key.justInstalled)
        UserDefaults.standard.set(r.notes, forKey: Key.justInstalledNotes)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        do { try p.run() } catch {
            UserDefaults.standard.removeObject(forKey: Key.justInstalled)
            show(.failed(message(error), r)); return
        }
        NSApp.terminate(nil)
    }

    func openPage(_ r: Release?) { NSWorkspace.shared.open(r?.pageURL ?? Self.releasesPage) }

    private func run(_ exe: String, _ args: [String]) async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let p = Process()
            p.executableURL = URL(fileURLWithPath: exe)
            p.arguments = args
            p.terminationHandler = { p in
                p.terminationStatus == 0 ? c.resume() : c.resume(throwing: Fail("解压失败"))
            }
            do { try p.run() } catch { c.resume(throwing: error) }
        }
    }

    private func message(_ e: Error) -> String { (e as? Fail)?.text ?? e.localizedDescription }

    // MARK: 窗口

    func show(_ phase: UpdateModel.Phase) {
        model.phase = phase
        let w = window ?? makeWindow()
        window = w
        bringToFront()
    }

    private func bringToFront() {
        guard let w = window else { return }
        NSApp.activate(ignoringOtherApps: true)
        if !w.isVisible { w.center() }
        w.makeKeyAndOrderFront(nil)
    }

    func closeWindow() { window?.close() }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 200),
                         styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
        w.title = "软件更新"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.level = .floating
        w.delegate = self
        let host = NSHostingController(rootView: UpdateView(model: model))
        host.sizingOptions = [.preferredContentSize]
        w.contentViewController = host
        return w
    }

    /// 关窗口：下载中就取消；有新版没处理就当「稍后提醒」
    func windowWillClose(_ n: Notification) {
        switch model.phase {
        case .downloading: cancelDownload()
        case .available(let r), .ready(let r, _): pending = r
        default: break
        }
    }

    // MARK: 关于

    func showAbout() { Features.shared.settings.show(page: .about) }

    struct Fail: Error { let text: String; init(_ t: String) { text = t } }
}

/// 下载进度和结果。文件要在回调里马上挪走，回调返回后系统就删了
final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var progress: (Int64, Int64) -> Void = { _, _ in }
    var finished: (Result<URL, Error>) -> Void = { _ in }
    var saveTo: URL?
    private var done = false

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didWriteData _: Int64, totalBytesWritten got: Int64, totalBytesExpectedToWrite total: Int64) {
        progress(got, max(total, 0))
    }

    func urlSession(_ s: URLSession, downloadTask t: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        done = true
        guard let dest = saveTo else { return }
        let code = (t.response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { finished(.failure(UpdateFeature.Fail("服务器返回 \(code)"))); return }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            finished(.success(dest))
        } catch { finished(.failure(error)) }
    }

    func urlSession(_ s: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error, !done { finished(.failure(error)) }
    }
}

// MARK: - 更新窗口

@MainActor
final class UpdateModel: ObservableObject {
    enum Phase {
        case checking
        case upToDate
        case available(Release)
        case downloading(Release, Int64, Int64)
        case verifying(Release)
        case ready(Release, URL)
        case installed(Release)
        case failed(String, Release?)
    }
    @Published var phase: Phase = .checking
    @Published var busy = false
    weak var owner: UpdateFeature?
}

struct UpdateView: View {
    @ObservedObject var model: UpdateModel

    var body: some View {
        HStack(alignment: .top, spacing: 18) {
            Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 72, height: 72)
            VStack(alignment: .leading, spacing: 0) { content }
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 24).padding(.top, 34).padding(.bottom, 20)
        .frame(width: 520)
    }

    private var current: String { model.owner?.currentVersion ?? "" }
    private var u: UpdateFeature? { model.owner }

    @ViewBuilder private var content: some View {
        switch model.phase {
        case .checking:
            title("正在检查更新…")
            bar(nil).padding(.top, 14)
            buttons { Button("取消") { u?.closeWindow() }.keyboardShortcut(.cancelAction) }
        case .upToDate:
            title("已经是最新版本")
            sub("Pounce \(current) 是最新的。")
            buttons { primary("好") { u?.closeWindow() } }
        case .available(let r):
            title("Pounce 有新版本了")
            sub("\(r.version) 可以下载了，你现在用的是 \(current)。")
            notes(r)
            HStack(spacing: 10) {
                Button("跳过这个版本") { u?.skip(r) }.controlSize(.large)
                Spacer()
                Button("稍后提醒") { u?.remindLater(r) }.keyboardShortcut(.cancelAction).controlSize(.large)
                primary("安装更新") { u?.download(r) }
            }
            .padding(.top, 20)
        case .downloading(let r, let got, let total):
            title("正在下载 \(r.version)")
            bar(total > 0 ? Double(got) / Double(total) : nil).padding(.top, 14)
            Text(total > 0 ? "\(mb(got)) / \(mb(total))" : (got > 0 ? mb(got) : "正在连接…"))
                .font(.callout).monospacedDigit().foregroundStyle(.secondary).padding(.top, 6)
            buttons { Button("取消") { u?.cancelDownload() }.keyboardShortcut(.cancelAction).controlSize(.large) }
        case .verifying(let r):
            title("正在核对 \(r.version)")
            bar(nil).padding(.top, 14)
            sub("确认安装包是作者签名的。")
        case .ready(let r, let app):
            title("\(r.version) 已下载好")
            sub("签名已核对。安装时 Pounce 会关掉，换成新版本后自动打开。")
            buttons {
                Button("稍后") { u?.closeWindow() }.keyboardShortcut(.cancelAction).controlSize(.large)
                primary("安装并重新打开") { u?.installAndRelaunch(r, app) }
            }
        case .installed(let r):
            title("已更新到 \(r.version)")
            sub("Pounce 已经换成新版本了。")
            notes(r)
            buttons {
                Button("看更新内容") { u?.openPage(r) }.controlSize(.large)
                primary("好") { u?.closeWindow() }
            }
        case .failed(let msg, let r):
            title("更新没成功")
            sub(msg).textSelection(.enabled)
            buttons {
                Button("打开下载页") { u?.openPage(r) }.controlSize(.large)
                Button("重试") { if let r { u?.download(r) } else { u?.check(manual: true) } }.controlSize(.large)
                primary("好") { u?.closeWindow() }
            }
        }
    }

    private func title(_ s: String) -> some View { Text(s).font(.system(size: 17, weight: .bold)) }

    private func sub(_ s: String) -> some View {
        Text(s).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.top, 6)
    }

    private func primary(_ s: String, _ f: @escaping () -> Void) -> some View {
        Button(s, action: f).keyboardShortcut(.defaultAction).controlSize(.large)
    }

    private func bar(_ v: Double?) -> some View {
        Group {
            if let v { ProgressView(value: v) } else { ProgressView().progressViewStyle(.linear) }
        }
        .controlSize(.small)
    }

    private func buttons<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        HStack(spacing: 10) { Spacer(); c() }.padding(.top, 20)
    }

    @ViewBuilder private func notes(_ r: Release) -> some View {
        let t = r.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty {
            Text("更新内容").font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary).padding(.top, 16)
            ScrollView {
                Text(t).font(.system(size: 13)).lineSpacing(3)
                    .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding(12)
            }
            .frame(height: 140)
            .background(RoundedRectangle(cornerRadius: 8).fill(.quaternary.opacity(0.5)))
            .padding(.top, 6)
        }
    }

    private func mb(_ b: Int64) -> String { String(format: "%.1f MB", Double(b) / 1_048_576) }
}

// MARK: - 设置里的「关于」

struct AboutPage: View {
    @ObservedObject var update: UpdateModel

    var body: some View {
        let u = update.owner
        Form {
            Section {
                VStack(spacing: 6) {
                    Image(nsImage: NSApp.applicationIconImage).resizable().interpolation(.high).frame(width: 96, height: 96)
                    Text("Pounce").font(.system(size: 22, weight: .bold))
                    Text("版本 \(u?.currentVersion ?? "")").font(.system(size: 13)).foregroundStyle(.secondary).textSelection(.enabled)
                    Text("作者 yie1d · MIT 许可证").font(.system(size: 12)).foregroundStyle(.tertiary)
                    Link("github.com/yie1d/pounce", destination: URL(string: "https://github.com/yie1d/pounce")!)
                        .font(.system(size: 12)).padding(.top, 2)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 14)
            }
            Section("更新") {
                LabeledContent {
                    Button(update.busy ? "检查中…" : "检查更新") { u?.check(manual: true) }.disabled(update.busy)
                } label: {
                    Text("上次检查")
                    Text(u?.lastCheck.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "还没检查过")
                }
                Toggle("每天自动检查", isOn: Binding(get: { u?.autoCheck ?? true }, set: { u?.autoCheck = $0 }))
            }
        }
    }
}
