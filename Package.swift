// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Pounce",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Pounce", targets: ["Pounce"]),
        .executable(name: "pounce-cli", targets: ["pounce-cli"]),
    ],
    targets: [
        // 热点循环：子串扫描、模糊打分、批量读目录
        .target(
            name: "CCore",
            path: "Sources/CCore",
            cSettings: [.unsafeFlags(["-O3"])]
        ),
        // 不依赖 AppKit：配置、条目、匹配、排序、各数据源、文件索引、剪贴板存储、翻译请求
        .target(
            name: "PounceCore",
            dependencies: ["CCore"],
            path: "Sources/PounceCore",
            resources: [.copy("Resources/pinyin.txt")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("sqlite3")]
        ),
        // AppKit 外壳：面板、热键、粘贴、iTerm、剪贴板监听、翻译小窗、设置窗口
        .executableTarget(
            name: "Pounce",
            dependencies: ["PounceCore"],
            path: "Sources/Pounce",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedFramework("Carbon"), .linkedFramework("Quartz")]
        ),
        // 命令行：调试搜索、看分数明细、测速
        .executableTarget(
            name: "pounce-cli",
            dependencies: ["PounceCore"],
            path: "Sources/pounce-cli",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PounceCoreTests",
            dependencies: ["PounceCore"],
            path: "Tests/PounceCoreTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
