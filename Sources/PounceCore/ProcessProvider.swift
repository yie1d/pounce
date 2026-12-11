import Foundation
import Darwin

/// 一个进程（或占着端口的进程）。
public struct ProcInfo: Sendable, Equatable {
    public var pid: Int32
    public var name: String
    public var path: String        // 可执行文件路径，拿不到是空
    public var rss: UInt64         // 常驻内存（字节）
    public var ports: [String]     // 「TCP 1420」「UDP 5353」，只有 port 查询才有
}

/// port / kill：查端口被谁占着、按名字找进程。结束进程由外壳做（ActionRunner）。
public final class ProcessProvider: Provider, @unchecked Sendable {
    public let modes: Set<Mode> = [.process]
    private let lock = NSLock()
    private var cache: (at: Date, list: [ProcInfo])?
    public init() {}

    /// lsof 一次约 100 ms，打字时 2 秒内复用
    func listeningCached() -> [ProcInfo] {
        lock.lock(); defer { lock.unlock() }
        if let c = cache, Date().timeIntervalSince(c.at) < 2 { return c.list }
        let l = Self.listening()
        cache = (Date(), l)
        return l
    }

    public func search(_ q: Query, limit: Int, cancel: CancelToken) -> [Item] {
        let text = q.text.trimmingCharacters(in: .whitespaces)
        if q.sub == "port" { return portItems(text, limit: limit) }
        return killItems(text, limit: limit)
    }

    // MARK: port

    func portItems(_ text: String, limit: Int) -> [Item] {
        let lower = text.lowercased()
        // 只打 port 时不列 UDP（5353 之类一大堆）；写了端口号才带上
        let wantUDP = Int(lower) != nil
        let all = listeningCached().compactMap { p -> ProcInfo? in
            var x = p
            if !wantUDP { x.ports = p.ports.filter { $0.hasPrefix("TCP") } }
            return x.ports.isEmpty ? nil : x
        }
        let hits = all.filter { p in
            lower.isEmpty || p.ports.contains { $0.split(separator: " ").last.map { $0.hasPrefix(lower) } ?? false }
                || p.name.lowercased().contains(lower)
        }
        if hits.isEmpty {
            let msg = text.isEmpty ? "没有在监听的端口" : "没有进程占着「\(text)」"
            return [Item(id: "port:none", kind: .message, title: msg, subtitle: "只看得到你自己的进程；系统进程要用 sudo lsof 查", icon: .symbol("network"))]
        }
        // 端口号完全对上的排前面，然后按端口号
        func firstPort(_ p: ProcInfo) -> Int { p.ports.compactMap { $0.split(separator: " ").last.flatMap { Int($0) } }.min() ?? Int.max }
        let sorted = hits.sorted { a, b in
            let ea = a.ports.contains { $0.hasSuffix(" " + lower) }, eb = b.ports.contains { $0.hasSuffix(" " + lower) }
            if ea != eb { return ea }
            return firstPort(a) < firstPort(b)
        }
        return sorted.prefix(limit).enumerated().map { k, p in
            let ports = p.ports.sorted { (Int($0.split(separator: " ").last ?? "") ?? 0) < (Int($1.split(separator: " ").last ?? "") ?? 0) }
                .map { $0.hasPrefix("UDP") ? String($0.dropFirst(4)) + "/udp" : String($0.dropFirst(4)) }
            return Self.item(p, title: ports.joined(separator: "  ") + "   " + p.name, score: 1_000_000 - k)
        }
    }

    /// lsof 列出 TCP 监听和 UDP 端口。只看得到当前用户的进程。
    static func listening() -> [ProcInfo] {
        let out = run("/usr/sbin/lsof", ["-nP", "-iTCP", "-sTCP:LISTEN", "-iUDP", "-FpcPn"])
        var byPid: [Int32: ProcInfo] = [:]
        var order: [Int32] = []
        var pid: Int32 = 0, name = "", proto = ""
        for line in out.split(separator: "\n") {
            guard let f = line.first else { continue }
            let v = String(line.dropFirst())
            switch f {
            case "p": pid = Int32(v) ?? 0; name = ""
            case "c": name = v
            case "P": proto = v
            case "n":
                guard pid > 0, let colon = v.lastIndex(of: ":") else { continue }
                let port = String(v[v.index(after: colon)...])
                guard Int(port) != nil else { continue }   // UDP 的 *:* 之类
                if byPid[pid] == nil {
                    let info = procInfo(pid)
                    byPid[pid] = ProcInfo(pid: pid, name: info?.name ?? name, path: info?.path ?? "", rss: info?.rss ?? 0, ports: [])
                    order.append(pid)
                }
                let tag = proto + " " + port
                if !(byPid[pid]!.ports.contains(tag)) { byPid[pid]!.ports.append(tag) }
            default: break
            }
        }
        return order.compactMap { byPid[$0] }
    }

    static func run(_ exe: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: exe)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: kill

    func killItems(_ text: String, limit: Int) -> [Item] {
        let me = getpid()
        let lower = text.lowercased()
        var list: [(ProcInfo, Int)] = []
        for pid in Self.allPids() where pid > 1 && pid != me {
            guard let p = Self.procInfo(pid) else { continue }
            let n = p.name.lowercased()
            let app = Self.appName(p.path)?.lowercased()
            var tier = 0
            if lower.isEmpty { tier = 1 }
            else if n == lower || app == lower { tier = 4 }
            else if n.hasPrefix(lower) || (app?.hasPrefix(lower) ?? false) { tier = 3 }
            else if n.contains(lower) || (app?.contains(lower) ?? false) { tier = 2 }
            else if String(pid) == text { tier = 4 }
            guard tier > 0 else { continue }
            list.append((p, tier))
        }
        if list.isEmpty {
            return [Item(id: "kill:none", kind: .message, title: "没找到叫「\(text)」的进程", icon: .symbol("questionmark.circle"))]
        }
        // 名字对得越准越前，一样的内存大的在前
        list.sort { a, b in a.1 != b.1 ? a.1 > b.1 : a.0.rss > b.0.rss }
        return list.prefix(limit).enumerated().map { k, x in Self.item(x.0, title: x.0.name, score: 1_000_000 - k) }
    }

    static func allPids() -> [Int32] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var buf = [Int32](repeating: 0, count: Int(n) + 64)
        let got = buf.withUnsafeMutableBytes { proc_listallpids($0.baseAddress, Int32($0.count)) }
        guard got > 0 else { return [] }
        return Array(buf.prefix(Int(got)))
    }

    /// 名字、路径、内存。别的用户的进程拿不到内存时 rss 为 0。
    static func procInfo(_ pid: Int32) -> ProcInfo? {
        var pathBuf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let pl = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
        let path = pl > 0 ? String(cString: pathBuf) : ""
        var nameBuf = [CChar](repeating: 0, count: 256)
        proc_name(pid, &nameBuf, UInt32(nameBuf.count))
        // proc_name 最多 32 个字，会截断；有路径就用路径里的名字
        var name = path.isEmpty ? String(cString: nameBuf) : (path as NSString).lastPathComponent
        guard !name.isEmpty else { return nil }
        var ti = proc_taskinfo()
        let sz = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &ti, Int32(MemoryLayout<proc_taskinfo>.size))
        let rss = sz == Int32(MemoryLayout<proc_taskinfo>.size) ? ti.pti_resident_size : 0
        return ProcInfo(pid: pid, name: name, path: path, rss: rss, ports: [])
    }

    /// 路径在某个 .app 里时，返回 app 名和 app 路径
    public static func appBundle(_ path: String) -> String? {
        guard let r = path.range(of: ".app/") else { return nil }
        return String(path[..<r.lowerBound]) + ".app"
    }
    static func appName(_ path: String) -> String? {
        appBundle(path).map { (($0 as NSString).lastPathComponent as NSString).deletingPathExtension }
    }

    static func mb(_ b: UInt64) -> String {
        b == 0 ? "" : b >= 1 << 30 ? String(format: "%.1f GB", Double(b) / Double(1 << 30)) : "\(b >> 20) MB"
    }

    static func item(_ p: ProcInfo, title: String, score: Int) -> Item {
        var sub = ["PID \(p.pid)"]
        if !p.rss.description.isEmpty, p.rss > 0 { sub.append(mb(p.rss)) }
        if !p.path.isEmpty { sub.append(Paths.shorten(p.path)) }
        let icon: Icon = appBundle(p.path).map { .file($0) } ?? (p.path.isEmpty ? .symbol("gearshape") : .file(p.path))
        return Item(id: "proc:\(p.pid)", kind: .process, title: title, subtitle: sub.joined(separator: " · "),
                    icon: icon, payload: .process(pid: p.pid, name: p.name, path: p.path), score: score)
    }
}
