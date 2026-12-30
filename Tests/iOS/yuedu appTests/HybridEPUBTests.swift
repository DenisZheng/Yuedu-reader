import CoreText
import CryptoKit
import Testing
import UIKit
@testable import YueduCoreText
@testable import yuedu_app

// 0.55.3 自动排版的固定 UTF-16 坐标，用于同版本重排与备份读回。0.30.1 的回退坐标另做跨版本对照。
enum SpanningTableFixture {
    static let phrase = "重复段落，向前一步。"
    static let body = "<p>BEGIN</p><table><tr><td rowspan='2'>WEST</td><td>NORTH</td></tr><tr><td>SOUTH</td></tr></table><p>AFTER</p>"
        + String(repeating: "<p>\(phrase)</p>", count: 45) + "<p>FINISH</p>"
    static let after = 19
    static let finish = 474
    static let lastParagraph = 464
    static let lastCursor = 467
    static let previousCursor = 457
}

@MainActor
@Suite(.serialized)
struct HybridEPUBTests {
    private func open(_ body: String, vertical: Bool = false, scroll: Bool = false,
                      mode: EPUBLayoutEngineMode = .browserAuto) async throws -> BrowserLayoutPageEngine {
        var entries = EPUBTestFixtures.proseSmoke().entries
        let head = vertical ? "<style>html { writing-mode: vertical-rl } rt { font-size: 50% }</style>" : ""
        let xhtml = EPUBTestFixtures.xhtml(title: "排版对照", body: body, head: head)
        entries["OPS/chapter1.xhtml"] = Data(xhtml.utf8)
        let url = try await EPUBTestFixtures.makeArchive(entries: entries)
        return try await openFile(url, vertical: vertical, scroll: scroll, mode: mode)
    }

    func openFile(_ url: URL, vertical: Bool = false, scroll: Bool = false,
                  mode: EPUBLayoutEngineMode = .browserAuto) async throws -> BrowserLayoutPageEngine {
        let session = try await PublicationSession.open(sourceURL: url)
        let size = CGSize(width: 320, height: 480)
        let settings = EPUBTestFixtures.renderSettings(writingMode: vertical ? .verticalRTL : .horizontal)
        let builder = EPUBAttributedStringBuilder(session: session, renderSize: size)
        let offsets = CharOffsetStore(directoryURL: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let delegate = CoreTextPageEngine(attributedBuilder: builder, renderSettings: settings, offsetStore: offsets)
        let engine = BrowserLayoutPageEngine(resource: EPUBBrowserLayoutResourceAdapter(session: session),
                                             delegate: delegate, settings: settings, mode: mode)
        engine.usesViewportScrolling = scroll
        await engine.start(renderSize: size, bookId: UUID().uuidString)
        if scroll { await engine.preloadChapter(at: 0) }
        return engine
    }

    @Test("新版跨行表格保留第 45 个重复段、书签和批注，重排与滚动不换正文")
    func retainedCoordinates() async throws {
        let phrase = SpanningTableFixture.phrase
        let body = SpanningTableFixture.body
        let engine = try await open(body)
        defer { engine.cancelPendingWork(cause: .readerTeardown) }
        let source = try #require(engine.chapterText(forSpine: 0))
        let text = source as NSString
        let last = text.range(of: phrase, options: .backwards)
        try #require(last.location == SpanningTableFixture.lastParagraph && last.location != text.range(of: phrase).location)
        let id = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let store = JSONFileReadingPositionStore(baseURL: directory)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let decoder = JSONDecoder()
        let cursor = CoreTextReadingPosition(spineIndex: 0, charOffset: last.location + 3)
        await store.save(cursor, for: id.uuidString)
        let item = try #require(try store.folderSyncItem(bookID: id))
        let sync = try encoder.encode(item)
        let restored = try decoder.decode(ReadingPositionSyncItem.self, from: sync)
        #expect(restored.position == cursor)
        let date = Date(timeIntervalSinceReferenceDate: 0)
        let marks = [
            Bookmark(chapterIndex: 0, chapterTitle: "", position: .init(spineIndex: 0, charOffset: SpanningTableFixture.finish),
                     id: id, date: date),
            Bookmark(chapterIndex: 0, chapterTitle: "", position: .init(spineIndex: 0, charOffset: last.location),
                     length: last.length, kind: .highlight, note: "45", excerpt: phrase,
                     id: try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000002")), date: date),
            Bookmark(chapterIndex: 0, chapterTitle: "", position: .init(spineIndex: 0, charOffset: SpanningTableFixture.after),
                     length: 5, kind: .underline, excerpt: "AFTER",
                     id: try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000003")), date: date)
        ]
        let data = try encoder.encode(marks)
        let decoded = try decoder.decode([Bookmark].self, from: data)
        #expect(decoded == marks)
        for width in [320, 390] {
            if width != 320 { await engine.invalidateLayout(newSize: CGSize(width: width, height: 480)) }
            let chapter = try #require(engine.chapterText(forSpine: 0)) as NSString
            #expect(chapter.isEqual(to: source))
            #expect(engine.choice(for: 0)?.isBrowser == true)
            #expect(chapter.range(of: "FINISH").location == decoded[0].position.charOffset)
            let position = try #require(store.loadSync(for: id.uuidString))
            #expect(position == restored.position)
            #expect(position.charOffset == chapter.range(of: phrase, options: .backwards).location + 3)
            for location in [position] + decoded.map(\.position) {
                let page = try #require(engine.pageIndex(for: location))
                let start = try #require(engine.readingPosition(forPage: page))
                let range = ReaderPageBookmarkRange.page(startingAt: start, in: engine)
                #expect(range.contains(location))
                if location == marks[0].position { #expect(range.pageBookmarks(in: decoded) == [marks[0]]) }
            }
            for mark in decoded.dropFirst() {
                let annotation = try #require(mark.coreTextTextAnnotation)
                try #require(NSMaxRange(annotation.range) <= chapter.length)
                #expect(chapter.substring(with: annotation.range) == mark.excerpt)
            }
        }
        let scroll = try await open(body, scroll: true)
        defer { scroll.cancelPendingWork(cause: .readerTeardown) }
        #expect(scroll.choice(for: 0)?.isBrowser == true)
        #expect(scroll.chapterText(forSpine: 0) == source)
        let digest = SHA256.hash(data: sync + data).map { String(format: "%02x", $0) }.joined()
        print("RECORD cursor=\(cursor.charOffset) repeated=\(last.location) payload=\(digest)")
    }

    @Test("同一 EPUB 的表格前后正文坐标", arguments: [
        "plain", "simple", "one", "span", "header", "nested", "caption", "vertical", "hidden", "comment", "column",
        "zero", "zeroCol", "inline", "css", "collapse", "captionHidden"
    ])
    func tableCoordinates(kind: String) async throws {
        let cell: String
        switch kind {
        case "span": cell = "<td rowspan='2'>WEST</td>"
        case "header": cell = "<th ROWSPAN=' 2 '>WEST</th>"
        case "zero": cell = "<td rowspan='0'>WEST</td>"
        case "zeroCol": cell = "<td colspan='0'>WEST</td>"
        case "one": cell = "<td rowspan='1'>WEST</td>"
        case "nested": cell = "<td><table><tr><td>WEST</td></tr></table></td>"
        default: cell = "<td>WEST</td>"
        }
        let caption = kind == "caption" ? "<caption>NAME</caption>" : ""
        let columns = kind == "column" ? "<colgroup><col/><col/></colgroup>" : ""
        var block = "<table>\(caption)\(columns)<tr>\(cell)<td>NORTH</td></tr><tr><td>SOUTH</td></tr></table>"
        if kind == "inline" { block = block.replacingOccurrences(of: "<table>", with: "<table style='display:inline-table'>") }
        if kind == "collapse" { block = block.replacingOccurrences(of: "<table>", with: "<table style='border-collapse:collapse'>") }
        if kind == "captionHidden" { block = block.replacingOccurrences(of: "<table>", with: "<table><caption style='display:none'>X</caption>") }
        if kind == "css" {
            block = "<div style='display:table'><div style='display:table-row'><div style='display:table-cell' rowspan='2'>WEST</div></div><div style='display:table-row'><div style='display:table-cell'>SOUTH</div></div></div>"
        }
        if kind == "plain" { block = "<p>WEST NORTH SOUTH</p>" }
        if kind == "hidden" || kind == "comment" {
            let span = "<table><tr><td rowspan='2'>X</td><td>Y</td></tr><tr><td>Z</td></tr></table>"
            block = (kind == "hidden" ? "<div style='display:none'>\(span)</div>" : "<!--\(span)-->") + "<p>WEST NORTH SOUTH</p>"
        }
        let body = "<p>BEGIN</p>" + block + "<p>AFTER</p>" + String(repeating: "<p>重复段落，向前一步。</p>", count: 45) + "<p>FINISH</p>"
        let engine = try await open(body, vertical: kind == "vertical")
        defer { engine.cancelPendingWork(cause: .readerTeardown) }
        let source = try #require(engine.chapterText(forSpine: 0))
        let text = source as NSString
        let after = text.range(of: "AFTER").location
        let finish = text.range(of: "FINISH").location
        try #require(after != NSNotFound && finish != NSNotFound)
        let browser = engine.choice(for: 0)?.isBrowser == true
        let digest = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        print("TABLEPOS kind=\(kind) browser=\(browser) after=\(after) finish=\(finish) full=\(digest)")
    }

    @Test("自动选择引擎后的正文坐标对照", arguments: [false, true])
    func routeOffsets(table: Bool) async throws {
        let block = table
            ? "<table><tr><td rowspan='2'>WEST</td><td>NORTH</td></tr><tr><td>SOUTH</td></tr></table>"
            : "<p>WEST NORTH SOUTH</p>"
        let engine = try await open("<p>BEGIN</p>" + block + "<p>AFTER</p>"
            + String(repeating: "<p>重复段落，向前一步。</p>", count: 45) + "<p>FINISH</p>")
        defer { engine.cancelPendingWork(cause: .readerTeardown) }
        let source = try #require(engine.chapterText(forSpine: 0)) as NSString
        let browser = engine.choice(for: 0)?.isBrowser == true
        for label in ["BEGIN", "AFTER", "FINISH"] {
            let offset = source.range(of: label).location
            try #require(offset != NSNotFound)
            let position = CoreTextReadingPosition(spineIndex: 0, charOffset: offset)
            let page = try #require(engine.pageIndex(for: position))
            let start = try #require(engine.readingPosition(forPage: page))
            #expect(start.spineIndex == 0 && start.charOffset <= offset)
            print("OFFSET table=\(table) browser=\(browser) marker=\(label) offset=\(offset) page=\(page) start=\(start.charOffset)")
        }
    }

    @Test("显式强制新版时跨行表格的第二行内容对齐到第二列")
    func rowSpan() async throws {
        let engine = try await open("""
        <table style="border-collapse:collapse"><tr><td rowspan="2">WEST</td><td>NORTH</td></tr>
        <tr><td>SOUTH</td></tr></table><p>TAIL</p>
        """, mode: .browserForced)
        defer { engine.cancelPendingWork(cause: .readerTeardown) }
        print("HYBRID table browser=\(engine.choice(for: 0)?.isBrowser == true)")
        let page = try #require(engine.pageViewController(at: 0) as? BrowserLayoutPageViewController)
        let items = page.pageView.displayList.items.compactMap { item -> DisplayTextItem? in
            if case .text(let t) = item { return t }; return nil
        }
        func box(_ label: String) throws -> CGRect {
            try #require(items.first { $0.text.contains(label) }).rect.rawValue
        }
        let west = try box("WEST"), north = try box("NORTH"), south = try box("SOUTH")
        print("HYBRID table west=\(west.minX) north=\(north.minX) south=\(south.minX)")
        #expect(north.minX >= west.maxX - 0.5)
        #expect(abs(north.minX - south.minX) < 0.5)
        #expect(south.minY > north.minY)
        #expect(try box("TAIL").minY > south.minY)
    }

    @Test("空锚点跳到下一段正文，重排后仍定位到同一段", arguments: [false, true])
    func anchorAndRuby(vertical: Bool) async throws {
        let repeated = String(repeating: "<p>相同的段落。落日照在重重山峦上。</p>", count: 54)
        let engine = try await open("<p><a href='#target'>前往</a><ruby>山路<rt>やまみち</rt></ruby></p>" + repeated
            + "<div id='target'></div><p>終点在这里。</p>", vertical: vertical)
        defer { engine.cancelPendingWork(cause: .readerTeardown) }
        let first = try #require(engine.pageViewController(at: 0) as? BrowserLayoutPageViewController)
        let text = first.pageView.displayList.items.compactMap { item -> DisplayTextItem? in
            if case .text(let t) = item { return t }; return nil
        }
        #expect(text.contains { $0.renderedTextOverride == "やまみち" })
        #expect(text.allSatisfy { $0.writingMode == (vertical ? .verticalRTL : .horizontal) })
        let link = try #require(first.pageView.interactionRegions.regions.first)
        #expect(link.href.hasSuffix("#target"))
        let source = try #require(engine.chapterText(forSpine: 0))
        let offset = (source as NSString).range(of: "終点").location
        try #require(offset != NSNotFound && offset > 0)
        for width in [320, 390] {
            if width != 320 { await engine.invalidateLayout(newSize: CGSize(width: width, height: 480)) }
            let anchor = engine.chapterAnchorOffsets(forSpine: 0)?["target"]
            print("HYBRID anchor vertical=\(vertical) width=\(width) anchor=\(anchor ?? -1) expected=\(offset)")
            #expect(anchor == offset)
            #expect(engine.chapterText(forSpine: 0) == source)
            let destination = try #require(engine.pageIndex(for: .init(spineIndex: 0, charOffset: offset)))
            #expect(destination > 0)
            let target = try #require(engine.pageViewController(at: destination) as? BrowserLayoutPageViewController)
            let drawn = target.pageView.displayList.items.compactMap { item -> String? in
                if case .text(let t) = item { return t.text }; return nil
            }.joined()
            #expect(drawn.contains("終点"))
        }
    }
}
