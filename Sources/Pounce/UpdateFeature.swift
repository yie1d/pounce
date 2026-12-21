import AppKit
import Security
import PounceCore

/// 自动更新：去 GitHub Releases 看最新版，有新的就问；点「更新」下载 Pounce.zip，
/// 核对签名（必须是作者的证书签的），替换当前的 Pounce.app 再重新打开。
/// 不用苹果开发者账号：更新包是 Pounce 自己下载的，系统不会给它打「来自网络」的标记，所以不用再跑 xattr。
/// 新旧版本是同一张证书签的，辅助功能、屏幕录制这些权限不会丢。
@MainActor
final class UpdateFeature {
    static let latestPage = URL(string: "https://github.com/yie1d/pounce/releases/latest")!
    static let latestAPI = URL(string: "https://api.github.com/repos/yie1d/pounce/releases/latest")!
    static let releasesPage = URL(string: "https://github.com/yie1d/pounce/releases")!
    /// 只认这张证书签的包（「yie1d Local Code Signing」的 SHA-1）
    static let requirement = #"identifier "com.yie1d.pounce" and certificate leaf = H"9E3D40FE137FFC3F1DE31A9450BABB8B47029294""#

    private let skippedKey = "update.skippedVersion"
    private let lastCheckKey = "update.lastCheck"
    private var busy = false
    private var timer: Timer?

    var currentVersion: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var buildNumber: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "" }

    /// 启动后过一会儿查一次，之后每 6 小时看看是不是满一天了
    func start() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.checkIfDue() }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkIfDue() }
        }
    }

    private func checkIfDue() {
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        guard Date().timeIntervalSince1970 - last > 23 * 3600 else { return }
        check(manual: false)
    }

    /// manual：用户点了「检查更新」——没有新版也要说一声，跳过的版本也照样提示
    func check(manual: Bool) {
        guard !busy else { if manual { Toast.show("正在检查更新…") }; return }
        busy = true
        if manual { Toast.show("正在检查更新…") }
        Task { @MainActor in
            defer { busy = false }
            do {
                // 版本号看 releases/latest 跳到哪个 tag（不受 API 次数限制）
                var req = URLRequest(url: Self.latestPage, timeoutInterval: 15)
                req.httpMethod = "HEAD"
                let (_, resp) = try await URLSession.shared.data(for: req)
                guard (resp as? HTTPURLResponse)?.statusCode == 200, let url = resp.url, var r = Release.fromLatestPage(url) else {
                    if manual { alert("检查更新失败", "GitHub 上没找到可用的版本。") }
                    return
                }
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: lastCheckKey)
                guard Release.isNewer(r.version, than: currentVersion) else {
                    if manual { alert("已经是最新版本", "现在用的是 \(currentVersion)。") }
                    return
                }
                if !manual, UserDefaults.standard.string(forKey: skippedKey) == r.version { return }
                r.notes = await Self.notes(for: r.version)
                offer(r)
            } catch {
                if manual { alert("检查更新失败", error.localizedDescription) }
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

    private func offer(_ r: Release) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Pounce \(r.version) 可以更新了"
        let notes = r.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        a.informativeText = "现在用的是 \(currentVersion)。" + (notes.isEmpty ? "" : "\n\n" + String(notes.prefix(1200)))
        a.addButton(withTitle: "更新")
        a.addButton(withTitle: "稍后")
        a.addButton(withTitle: "跳过这个版本")
        switch a.runModal() {
        case .alertFirstButtonReturn: install(r)
        case .alertThirdButtonReturn: UserDefaults.standard.set(r.version, forKey: skippedKey)
        default: break
        }
    }

    // MARK: 安装

    private func install(_ r: Release) {
        let dest = Bundle.main.bundleURL
        guard FileManager.default.isWritableFile(atPath: dest.deletingLastPathComponent().path) else {
            alert("没法自动更新", "没有权限改 \(dest.deletingLastPathComponent().path)。请到 GitHub 下载新版手动替换。", openPage: r.pageURL)
            return
        }
        busy = true
        Toast.show("正在下载 \(r.version)…")
        Task { @MainActor in
            defer { busy = false }
            do {
                let work = FileManager.default.temporaryDirectory.appendingPathComponent("pounce-update-\(UUID().uuidString)")
                try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
                let (tmp, resp) = try await URLSession.shared.download(from: r.zipURL)
                guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw Fail("下载失败（\((resp as? HTTPURLResponse)?.statusCode ?? 0)）") }
                let zip = work.appendingPathComponent("Pounce.zip")
                try FileManager.default.moveItem(at: tmp, to: zip)
                try await run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path])
                let app = work.appendingPathComponent("Pounce.app")
                guard FileManager.default.fileExists(atPath: app.path) else { throw Fail("安装包里没有 Pounce.app") }
                try Self.verify(app)
                relaunch(replacing: dest, with: app)
            } catch {
                alert("更新失败", (error as? Fail)?.text ?? error.localizedDescription, openPage: r.pageURL)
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
        guard status == errSecSuccess else { throw Fail("新版本的签名对不上（\(status)），没有安装。") }
    }

    /// 写一段小脚本：等 Pounce 退出，旧的挪走、新的放进去、重新打开；放不进去就把旧的挪回来
    private func relaunch(replacing dest: URL, with app: URL) {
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
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        do { try p.run() } catch { alert("更新失败", error.localizedDescription); return }
        NSApp.terminate(nil)
    }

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

    private func alert(_ title: String, _ text: String, openPage: URL? = nil) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        a.addButton(withTitle: "好")
        if openPage != nil { a.addButton(withTitle: "打开下载页") }
        if a.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(openPage ?? Self.releasesPage) }
    }

    // MARK: 关于

    func showAbout() {
        let credits = NSMutableAttributedString(string: "作者 yie1d\n", attributes: [.font: NSFont.systemFont(ofSize: 11)])
        credits.append(NSAttributedString(string: "github.com/yie1d/pounce", attributes: [
            .font: NSFont.systemFont(ofSize: 11), .link: URL(string: "https://github.com/yie1d/pounce")!]))
        let center = NSMutableParagraphStyle()
        center.alignment = .center
        credits.addAttribute(.paragraphStyle, value: center, range: NSRange(location: 0, length: credits.length))
        NSApp.activate(ignoringOtherApps: true)
        NSApp.orderFrontStandardAboutPanel(options: [
            .applicationName: "Pounce",
            .applicationVersion: currentVersion,
            .version: buildNumber,
            .credits: credits,
        ])
    }

    struct Fail: Error { let text: String; init(_ t: String) { text = t } }
}
