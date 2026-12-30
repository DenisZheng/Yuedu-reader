import XCTest

/// 搜尋 → 搜尋範圍 (FB-329): while the sheet's own source search is active, its ✓ stays on screen
/// and saves the scope; the reader no longer has to end the search with its ✕ first.
///
/// Two local book sources, never asked anything: the test only picks among them.
final class SearchSourceScopeSheetUITests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        continueAfterFailure = false
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchSourceScopeSheet-\(UUID().uuidString)")
        let sources = directory.appendingPathComponent("sources")
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("shelf"), withIntermediateDirectories: true)
        func source(_ name: String, host: String) -> [String: Any] {
            [
                "bookSourceName": name,
                "bookSourceUrl": "http://\(host).localhost:18799",
                "bookSourceType": 0,
                "searchUrl": "http://\(host).localhost:18799/search?q={{key}}",
                "ruleSearch": ["bookList": "class.book", "name": "tag.h3@text"],
                "enabled": true,
            ]
        }
        try JSONSerialization.data(withJSONObject: [source("Alpha Scope", host: "alpha"),
                                                    source("Beta Scope", host: "beta")])
            .write(to: sources.appendingPathComponent("book_sources.json"))
    }

    override func tearDownWithError() throws {
        XCUIApplication().terminate()
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    @MainActor
    func testConfirmStaysWhileSearchingSources() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW", "-no-official-modules",
                               "-onboarding.completed", "YES", "-yd_source_disclaimer_accepted", "YES",
                               "-yd_icloud_auto_sync", "NO",
                               "-yd_search_source_scope_mode", "all",
                               "-yd_search_source_scope_selected_urls", "()",
                               "-shelf-test-dir", directory.appendingPathComponent("shelf").path,
                               "-book-source-store-dir", directory.appendingPathComponent("sources").path]
        app.launch()

        // Fork: 搜尋由探索的放大鏡推入，未恢复独立搜索Tab、StoreKit或会员测试。
        app.openSearchPage()
        let scope = app.buttons["搜尋範圍"].firstMatch
        XCTAssertTrue(scope.waitForExistence(timeout: 15), app.debugDescription)
        XCTAssertEqual(scope.value as? String, "全部來源配置")
        scope.tap()

        let custom = app.buttons["自選來源配置"].firstMatch
        XCTAssertTrue(custom.waitForExistence(timeout: 5), app.debugDescription)
        custom.tap()
        let clear = app.buttons["清除"].firstMatch
        XCTAssertTrue(clear.waitForExistence(timeout: 5), app.debugDescription)
        clear.tap()

        let field = app.searchFields["搜尋來源配置"].firstMatch
        if !field.waitForExistence(timeout: 3) {
            // iOS 17 keeps the field in the bar's drawer, hidden until the list is pulled down.
            let list = app.buttons["全選"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            list.press(forDuration: 0.05, thenDragTo: list.withOffset(CGVector(dx: 0, dy: 200)))
        }
        XCTAssertTrue(field.waitForExistence(timeout: 5), app.debugDescription)
        field.tap()
        // Latin letters: typing Chinese through XCUITest submits early on the iOS 27 simulator.
        field.typeText("Alpha")

        let row = app.buttons["Alpha Scope"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5), app.debugDescription)
        XCTAssertFalse(app.buttons["Beta Scope"].exists, "the search narrows the list")
        // 键盘展开时底部搜索栏可能遮住行的下半部，点按上半部的书源名称。
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.3)).tap()
        XCTAssertTrue(row.isSelected, app.debugDescription)

        let done = app.buttons["完成"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 3), "✓ is on screen while searching\n\(app.debugDescription)")
        XCTAssertTrue(done.isEnabled, app.debugDescription)
        XCTAssertTrue(done.isHittable, app.debugDescription)
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "scope-sheet-searching"
        attachment.lifetime = .keepAlways
        add(attachment)
        done.tap()

        XCTAssertTrue(scope.waitForExistence(timeout: 5), app.debugDescription)
        let saved = NSPredicate(format: "value CONTAINS %@", "1")
        expectation(for: saved, evaluatedWith: scope)
        waitForExpectations(timeout: 5)
    }
}
