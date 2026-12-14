import Foundation
import PounceCore

// 用法：pounce-cli search "<输入框里的文字>"   打印结果和分数
//       pounce-cli bench "<文字>" [次数]       测速
//       pounce-cli files-scan                 全量扫描文件索引并存快照，打印耗时、条数、内存
//       pounce-cli files-load                 从快照加载，打印耗时
//       pounce-cli files-watch [目录]         新建 / 删除一个临时文件，测多久能搜到 / 搜不到
//       pounce-cli files-has <路径>            从快照启动、回放 FSEvents 后看路径在不在索引里
//       pounce-cli files-dump                 打印索引里所有路径
let args = CommandLine.arguments
if args.count >= 2, args[1].hasPrefix("files-") {
    FilesCLI.run(args)
    exit(0)
}
guard args.count >= 3 else {
    print("用法: pounce-cli search|bench \"<输入>\" [次数]")
    exit(1)
}
let (config, err) = Config.load()
if let err { print("配置: \(err)") }
let engine = Engine(config: config, learner: Learner(file: nil))
for p in CoreProviders.make() { engine.register(p) }

let q = engine.parse(args[2])
// fd 模式：先把文件索引准备好（有快照就加载，没有就扫）
if q.mode == .files, let fp = engine.provider(FilesProvider.self) {
    let info = fp.index.startSync(watch: false)
    let st = fp.index.stats()
    print(info.fromSnapshot ? String(format: "索引：快照加载 %.0f ms", info.loadMs)
                            : String(format: "索引：全量扫描 %.0f ms（%@）", info.scanMs, info.reason), "条目 \(st.files)")
}
switch args[1] {
case "search":
    print("模式 \(q.mode.rawValue)  词 \(q.terms)  类型 \(q.types)")
    for it in engine.search(q, limit: 30) {
        let hl = it.highlights.isEmpty ? "" : " hl\(it.highlights)"
        print(String(format: "%9d", it.score), it.latched ? "★" : " ", "[\(it.kind.rawValue)]", it.title, "—", it.subtitle + hl)
    }
case "bench":
    let n = args.count > 3 ? Int(args[3]) ?? 20 : 20
    var times: [Double] = []
    for _ in 0..<n {
        let t0 = DispatchTime.now().uptimeNanoseconds
        _ = engine.search(q, limit: 50)
        times.append(Double(DispatchTime.now().uptimeNanoseconds - t0) / 1e6)
    }
    times.sort()
    print(String(format: "中位 %.2f ms，最慢 %.2f ms（%d 次）", times[n / 2], times.last ?? 0, n))
default:
    print("未知命令")
}
