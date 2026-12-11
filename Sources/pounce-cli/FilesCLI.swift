import Foundation
import PounceCore

/// 文件索引的调试子命令。
enum FilesCLI {
    static func run(_ args: [String]) {
        let (config, err) = Config.load()
        if let err { print("配置: \(err)") }
        let engine = Engine(config: config, learner: Learner(file: nil))
        for p in CoreProviders.make() { engine.register(p) }
        guard let fp = engine.provider(FilesProvider.self) else { print("没有 FilesProvider"); return }
        let index = fp.index
        print("快照：\(Paths.shorten(index.snapshotPath))")
        switch args[1] {
        case "files-scan":
            try? FileManager.default.removeItem(atPath: index.snapshotPath)
            let info = index.startSync(watch: false)
            report(index, String(format: "全量扫描 %.0f ms", info.scanMs))
            let attrs = try? FileManager.default.attributesOfItem(atPath: index.snapshotPath)
            print("快照大小 \(mb((attrs?[.size] as? Int) ?? 0))")
        case "files-load":
            let info = index.startSync(watch: false)
            report(index, info.fromSnapshot ? String(format: "快照加载 %.0f ms", info.loadMs)
                                             : String(format: "没用快照（%@），全量扫描 %.0f ms", info.reason, info.scanMs))
        case "files-watch":
            let dir = args.count > 2 ? Paths.expand(args[2]) : NSTemporaryDirectory()
            let info = index.startSync(watch: true)
            report(index, info.fromSnapshot ? String(format: "快照加载 %.0f ms", info.loadMs) : String(format: "全量扫描 %.0f ms", info.scanMs))
            // 先等回放的历史事件处理完
            Thread.sleep(forTimeInterval: 1.0)
            index.waitIdle()
            var adds: [Double] = [], dels: [Double] = []
            for _ in 0..<5 {
                let token = "souwatch" + String(UInt32.random(in: 100_000...999_999))
                let path = (dir as NSString).appendingPathComponent(token + ".txt")
                let q = engine.parse("fd " + token)
                let t0 = DispatchTime.now().uptimeNanoseconds
                guard FileManager.default.createFile(atPath: path, contents: Data("x".utf8)) else { print("建不了 \(path)"); return }
                if let ms = waitUntil(t0, { !engine.search(q).filter { $0.kind == .file }.isEmpty }) { adds.append(ms) } else { print("10 秒内没搜到") }
                let t1 = DispatchTime.now().uptimeNanoseconds
                try? FileManager.default.removeItem(atPath: path)
                if let ms = waitUntil(t1, { !index.contains(path: path) }) { dels.append(ms) } else { print("10 秒内没删掉") }
            }
            print("新建到能搜到（ms）：", adds.map { String(format: "%.0f", $0) }.joined(separator: " "))
            print("删除到索引里没了（ms）：", dels.map { String(format: "%.0f", $0) }.joined(separator: " "))
        case "files-dump":
            // 打印索引里所有路径（不回放）
            _ = index.startSync(watch: false)
            for p in index.allPaths() { print(p) }
        case "files-has":
            // 从快照启动并回放 FSEvents 历史，看某个路径在不在索引里，然后存盘
            guard args.count > 2 else { print("用法: pounce-cli files-has <路径>"); return }
            let info = index.startSync(watch: true)
            report(index, info.fromSnapshot ? String(format: "快照加载 %.0f ms", info.loadMs) : String(format: "全量扫描 %.0f ms", info.scanMs))
            let t0 = DispatchTime.now().uptimeNanoseconds
            let p = Paths.expand(args[2])
            let want = FileManager.default.fileExists(atPath: p)
            if let ms = waitUntil(t0, { index.contains(path: p) == want }) {
                print(String(format: "回放后索引和磁盘一致（%@）用了 %.0f ms", want ? "在" : "不在", ms))
            } else { print("10 秒内索引和磁盘不一致：磁盘上\(want ? "有" : "没有")") }
            index.saveNow()
        default:
            print("未知命令")
        }
    }

    static func waitUntil(_ t0: UInt64, _ cond: () -> Bool) -> Double? {
        while true {
            if cond() { return Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6 }
            if DispatchTime.now().uptimeNanoseconds - t0 > 10_000_000_000 { return nil }
            usleep(5000)
        }
    }

    static func report(_ index: FileIndex, _ head: String) {
        let st = index.stats()
        print(head, "条目 \(st.files)", "索引估算 \(mb(st.bytes))", "进程 footprint \(mb(footprint()))")
    }

    static func mb(_ b: Int) -> String { String(format: "%.1f MB", Double(b) / 1_048_576) }

    static func footprint() -> Int {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return kr == KERN_SUCCESS ? Int(info.phys_footprint) : 0
    }
}
