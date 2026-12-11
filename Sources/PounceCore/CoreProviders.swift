import Foundation

/// 不依赖 AppKit 的数据源。文件、剪贴板等由各自模块在这里登记。
public enum CoreProviders {
    public static func make() -> [Provider] {
        [AppsProvider(), CommandsProvider(), WebProvider(), ShellProvider(), EntriesProvider(), BrowseProvider(), FilesProvider(), CalcProvider(), ProcessProvider(), TypeHintProvider()]
    }
}
