import Foundation
import Testing
@testable import PounceCore

/// 检查更新：比版本号、读 GitHub 返回
@Suite struct UpdateTests {
    @Test func compareVersions() {
        #expect(Release.isNewer("0.3.0", than: "0.2.0"))
        #expect(Release.isNewer("0.10.0", than: "0.9.1"), "按数字比，不按字符")
        #expect(Release.isNewer("1.0", than: "0.9.9"))
        #expect(!Release.isNewer("0.2.0", than: "0.2.0"))
        #expect(!Release.isNewer("0.2", than: "0.2.0"), "少一段当 0")
        #expect(!Release.isNewer("0.1.9", than: "0.2.0"))
    }

    @Test func versionFromLatestPage() throws {
        let r = try #require(Release.fromLatestPage(URL(string: "https://github.com/yie1d/pounce/releases/tag/v0.3.0")!))
        #expect(r.version == "0.3.0")
        #expect(r.zipURL.absoluteString == "https://github.com/yie1d/pounce/releases/download/v0.3.0/Pounce.zip")
        #expect(Release.fromLatestPage(URL(string: "https://github.com/yie1d/pounce/releases")!) == nil, "没有版本就没跳过去")
    }

    @Test func parseGitHubRelease() throws {
        let json = """
        {"tag_name": "v0.3.0", "body": "新功能", "html_url": "https://github.com/yie1d/pounce/releases/tag/v0.3.0",
         "assets": [{"name": "other.txt", "browser_download_url": "https://x/other.txt"},
                    {"name": "Pounce.zip", "browser_download_url": "https://github.com/yie1d/pounce/releases/download/v0.3.0/Pounce.zip"}]}
        """
        let r = try #require(Release.parse(Data(json.utf8)))
        #expect(r.version == "0.3.0")
        #expect(r.notes == "新功能")
        #expect(r.zipURL.lastPathComponent == "Pounce.zip")
        #expect(Release.parse(Data(#"{"tag_name": "v1", "assets": []}"#.utf8)) == nil, "没有安装包")
    }
}
