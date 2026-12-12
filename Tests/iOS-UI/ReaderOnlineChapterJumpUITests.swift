import XCTest

/// 使用 scripts/reader_chrome_fixture.py 的 /book/<id>/<n>，书架和书源均放在本次测试的临时目录。
final class ReaderOnlineChapterJumpUITests: XCTestCase {
    @MainActor
    func testPagedJumpToUncachedChapter() throws {
        try checkJump(scroll: false)
    }

    @MainActor
    func testScrollJumpToUncachedChapter() throws {
        try checkJump(scroll: true)
    }

    @MainActor
    func testVerticalJumpToUncachedChapter() throws {
        try checkJump(scroll: false, vertical: true)
    }

    @MainActor
    private func checkJump(scroll: Bool, vertical: Bool = false) throws {
        continueAfterFailure = false
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { do { try FileManager.default.removeItem(at: directory) } catch { XCTFail("清理隔离目录失败：\(error)") } }
        let title = "目錄跳章測試"
        let sourceID = UUID().uuidString
        let bookID = UUID().uuidString
        let base = "http://localhost:18771"
        let source: [String: Any] = [
            "id": sourceID, "bookSourceName": "合成文本源", "bookSourceUrl": base,
            "bookSourceType": 0, "enabled": true, "ruleContent": ["content": "id.content@html"],
        ]
        let chapters: [[String: Any]] = (1...60).map { number in
            ["index": number - 1, "title": "第\(number)章", "url": "\(base)/book/\(bookID)/\(number)"]
        }
        let book: [String: Any] = [
            "id": bookID, "title": title, "author": "測試作者", "source": "合成文本源", "contentFilename": "",
            "currentPosition": 0, "addedDate": Date().timeIntervalSinceReferenceDate,
            "isOnline": true, "bookSourceId": sourceID, "bookInfoURL": "\(base)/book/\(bookID)",
            "onlineChapters": chapters, "totalChapterNum": chapters.count,
        ]
        try JSONSerialization.data(withJSONObject: [source]).write(to: directory.appendingPathComponent("book_sources.json"))
        try JSONSerialization.data(withJSONObject: [book]).write(to: directory.appendingPathComponent("books_meta.json"))
        // 已保存的主题会盖过单项启动参数。用启动参数域的 Data 临时指定排版，保留模拟器原设置。
        func settings(_ values: [String: Any]) throws -> String {
            let data = try JSONSerialization.data(withJSONObject: values)
            return "<" + data.map { String(format: "%02x", $0) }.joined() + ">"
        }
        let writingMode = vertical ? "verticalRTL" : "horizontal"
        let app = XCUIApplication()
        app.launchArguments = [
            "-no-official-modules", "-onboarding.completed", "YES", "-AppleLanguages", "(zh-Hant)", "-AppleLocale", "zh_TW",
            "-yd_source_disclaimer_accepted", "YES", "-shelf-test-dir", directory.path, "-book-source-store-dir", directory.path,
            "-yd_page_turn_style", "滑動", "-yd_scroll_mode", scroll ? "YES" : "NO",
            "-yd_reader_writing_mode", writingMode,
            "-yd_reading_settings_global", try settings(["writingMode": writingMode, "scrollMode": scroll, "bottomJustify": true]),
            "-yd_reading_settings_builtin_themes", try settings([:]),
        ]
        app.launch()
        defer { app.terminate() }
        let shelf = app.rootTab("書架")
        XCTAssertTrue(shelf.waitForExistence(timeout: 15))
        shelf.tap()
        let entry = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", title)).firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        func body(_ number: Int) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "（\(number)-")).firstMatch
        }
        let middle = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        func tapTool(_ id: String) {
            let tool = app.buttons[id].firstMatch
            if !tool.isHittable { middle.tap() }
            XCTAssertTrue(tool.waitForExistence(timeout: 5))
            tool.tap()
        }
        func jump(to number: Int, uncached: Bool, viaSearch: Bool) {
            tapTool("reader_tool_tableOfContents")
            let search = app.searchFields.firstMatch
            XCTAssertTrue(search.waitForExistence(timeout: 5))
            if viaSearch {
                search.tap()
                search.typeText(String(number))
            }
            let row = vertical
                ? app.buttons.matching(NSPredicate(format: "value == %@", "未下載")).firstMatch
                : app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "第\(number)章")).firstMatch
            if !viaSearch {
                for _ in 0..<8 where !row.isHittable { app.swipeUp(velocity: .slow) }
            }
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(row.isHittable)
            XCTAssertEqual(row.value as? String == "未下載", uncached)
            // 按同一帧的行位置点击空白，避免 XCUI 合成点击时再次解析复用行得到无限坐标。
            let frame = row.frame
            let screen = app.frame
            XCTAssertEqual(frame.height > frame.width, vertical)
            let point = CGPoint(x: frame.minX + frame.width * 0.55, y: frame.midY)
            guard !frame.isEmpty, screen.contains(point) else {
                XCTFail("目录行点击位置不可见：\(frame)")
                return
            }
            app.coordinate(withNormalizedOffset: CGVector(dx: (point.x - screen.minX) / screen.width,
                                                         dy: (point.y - screen.minY) / screen.height)).tap()
            XCTAssertTrue(search.waitForNonExistence(timeout: 5), "点击第 \(number) 章空白处后目录没有关闭")
            XCTAssertTrue(body(number).waitForExistence(timeout: 10), "目录关闭后没有显示第 \(number) 章正文")
        }
        XCTAssertTrue(body(1).waitForExistence(timeout: 15), "首章正文未显示")
        if scroll {
            let first = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "（1-1）")).firstMatch
            let before = first.frame.minY
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
            start.press(forDuration: 0.05, thenDragTo: middle)
            XCTAssertTrue(!first.exists || first.frame.minY < before - 20, "正文没有实际滚动")
        }
        jump(to: 40, uncached: true, viaSearch: vertical)
        if !vertical {
            jump(to: 1, uncached: false, viaSearch: true)
            tapTool("reader_back_button")
            XCTAssertTrue(entry.waitForExistence(timeout: 10))
            entry.tap()
            XCTAssertTrue(body(1).waitForExistence(timeout: 10))
            jump(to: 40, uncached: false, viaSearch: true)
        }
    }
}
