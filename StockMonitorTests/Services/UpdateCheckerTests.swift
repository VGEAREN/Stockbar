import Foundation
import XCTest
@testable import Stockbar

final class UpdateCheckerTests: XCTestCase {
    func test_isNewer_semverComparison() {
        XCTAssertTrue(UpdateChecker.isNewer("1.4.3", than: "1.4.2"))
        XCTAssertTrue(UpdateChecker.isNewer("1.10.0", than: "1.9.9"))
        XCTAssertTrue(UpdateChecker.isNewer("2.0.0", than: "1.9.9"))
        XCTAssertFalse(UpdateChecker.isNewer("1.4.3", than: "1.4.3"))
        XCTAssertFalse(UpdateChecker.isNewer("1.4.2", than: "1.4.3"))
        XCTAssertFalse(UpdateChecker.isNewer("1.4", than: "1.4.0"))
    }

    func test_parseSHA256_extractsFromMarkdownAndHTML() {
        let hash = "1b5b6124414999425d67f458778bb042bed3baf0f4e5768d99b073bb1a75a3c1"
        let markdown = "SHA-256: \(hash)\n\n**Full Changelog**: https://example.com"
        XCTAssertEqual(UpdateChecker.parseSHA256(from: markdown), hash)

        let html = "<div class=\"markdown-body\"><p>SHA-256: \(hash)</p></div>"
        XCTAssertEqual(UpdateChecker.parseSHA256(from: html), hash)

        XCTAssertNil(UpdateChecker.parseSHA256(from: "No hash here"))
        XCTAssertNil(UpdateChecker.parseSHA256(from: nil))
    }

    func test_parseWebLatestTag_jsonAndRedirectFallback() {
        let json = Data(#"{"id":494152497,"tag_name":"v1.4.3"}"#.utf8)
        XCTAssertEqual(UpdateChecker.parseWebLatestTag(data: json, finalURL: nil), "v1.4.3")

        let html = Data("<html><body>redirected page</body></html>".utf8)
        let url = URL(string: "https://github.com/VGEAREN/Stockbar/releases/tag/v1.4.4")
        XCTAssertEqual(UpdateChecker.parseWebLatestTag(data: html, finalURL: url), "v1.4.4")

        XCTAssertNil(UpdateChecker.parseWebLatestTag(data: html, finalURL: URL(string: "https://github.com/VGEAREN/Stockbar")))
    }

    func test_parseDMGURL_fromExpandedAssetsHTML() {
        let html = """
        <ul>
          <li><a href="/VGEAREN/Stockbar/releases/download/v1.4.3/Stockbar-v1.4.3.dmg" rel="nofollow">Stockbar-v1.4.3.dmg</a></li>
        </ul>
        """
        XCTAssertEqual(
            UpdateChecker.parseDMGURL(fromExpandedAssets: html),
            URL(string: "https://github.com/VGEAREN/Stockbar/releases/download/v1.4.3/Stockbar-v1.4.3.dmg")
        )
        XCTAssertNil(UpdateChecker.parseDMGURL(fromExpandedAssets: "<a href=\"/foo/bar.zip\">zip</a>"))
    }

    @MainActor
    func test_finish_preservesStatusUntilTimeout() async {
        let checker = UpdateChecker.shared
        checker.isBusy = true
        checker.finish("已是最新版本", clearAfter: 150_000_000)

        XCTAssertFalse(checker.isBusy)
        XCTAssertEqual(checker.status, "已是最新版本", "Status message must not be immediately cleared")

        try? await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(checker.status, "", "Status message should auto-clear after delay")
    }
}
