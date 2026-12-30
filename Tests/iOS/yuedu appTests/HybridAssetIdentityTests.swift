import Foundation
import Testing
@testable import yuedu_app

@MainActor
@Suite(.serialized)
struct HybridAssetIdentityTests {
    @Test("同一书架记录对应不同 EPUB 时，比较两个备份端能识别的内容")
    func differentEditions() async throws {
        let id = UUID()
        var book = ReadingBook(id: id, title: "测试", source: "local_epub", contentFilename: "same.epub")
        book.bookmarks = [Bookmark(chapterIndex: 0, chapterTitle: "", position: .init(spineIndex: 0, charOffset: 0),
                                   length: 2, kind: .highlight, excerpt: "相同")]
        var shelves = [Data]()
        var assets = [String]()
        var chapters = [String]()
        for last in ["甲", "乙"] {
            let device = try FolderSyncLibraryAdapterTests.Device()
            defer { device.cleanup() }
            var entries = EPUBTestFixtures.proseSmoke().entries
            entries["OPS/chapter1.xhtml"] = Data(EPUBTestFixtures.xhtml(
                title: "内容", body: "<p>相同开头</p><p>结尾\(last)</p>").utf8)
            let url = try await EPUBTestFixtures.makeArchive(entries: entries)
            let file = device.documents.appendingPathComponent(book.contentFilename)
            try FileManager.default.copyItem(at: url, to: file)
            let engine = try await HybridEPUBTests().openFile(file)
            defer { engine.cancelPendingWork(cause: .readerTeardown) }
            let chapter = try #require(engine.chapterText(forSpine: 0))
            try #require(chapter.hasPrefix("相同") && chapter.contains(last))
            chapters.append(chapter)
            device.store.saveReadingBook(book)
            let prepared = try await device.prepare(id)
            assets.append(prepared.book.assetSHA256)
            let local = WebDAVProductionLocalData(rss: RSSStore(storageDirectory: device.root.appendingPathComponent("rss")),
                bookStore: device.store, documentsDirectory: device.documents, fileOverrides: [.bookshelf: device.shelf],
                recoveryDirectory: device.root.appendingPathComponent("journal"))
            let exported = try await local.export(.bookshelf)
            let data = try #require(exported)
            let json = try JSONSerialization.jsonObject(with: data)
            shelves.append(try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]))
        }
        try #require(chapters[0] != chapters[1] && assets[0] != assets[1])
        print("IDENTITY chaptersDiffer=true folderDigestsDiffer=true shelfFieldsIdentical=\(shelves[0] == shelves[1])")
        #expect(shelves[0] != shelves[1])
        for i in 0...1 {
            let books = try JSONDecoder().decode([ReadingBook].self, from: shelves[i])
            #expect(books.first?.epubAssetSHA256 == assets[i])
        }
    }
}
