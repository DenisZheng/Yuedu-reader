import Foundation
import Testing
@testable import yuedu_app

/// Deleting a book removes its files at once, so the shelf file has to lose the record at
/// once too. With the record left to the 2-second debounced save, an app killed in between
/// came back with the book on the shelf and no file behind it (2026-10-11: the reader stopped
/// at 「TXT 目錄修復未完成」 on a book a UI test had deleted just before the app was terminated).
@Suite("Book deletion persistence", .serialized)
@MainActor
struct BookDeletionPersistenceTests {
    @Test("批删一百本在线书只发布一次、写入一份书架，未选中的书保留")
    func batchDelete() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("books_meta.json")
        let store = BookStore(metadataFileURL: file)
        let books = (0...100).map { index in
            var book = ReadingBook(title: "合成书\(index)", source: "https://batch.invalid/\(index)", contentFilename: "")
            book.isOnline = true
            return book
        }
        store.replaceBooksFromSync(books)
        store.waitForQueuedWrites()
        let writes = DiskWriteTally.total("shelf").count
        let revision = store.mutationRevision
        let ids = Set(books.dropLast().map(\.id))
        let start = ContinuousClock.now
        store.delete(bookIDs: ids)
        let elapsed = start.duration(to: .now)
        store.waitForQueuedWrites()
        let changes = store.mutationRevision - revision
        let delta = DiskWriteTally.total("shelf").count - writes
        print("DELETE_SCALE books=100 changes=\(changes) writes=\(delta) main=\(elapsed)")
        #expect(delta == 1)
        #expect(changes == 1)
        #expect(BookStore(metadataFileURL: file).books.map(\.id) == [books[100].id])
    }

    @Test("批删已读书只发布一次最近阅读，按阅读时间保留最新十本")
    func batchReadHistory() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "BookDeletionPersistenceTests.\(UUID())"
        let defaults = try #require(HistoryDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = BookStore(metadataFileURL: root.appendingPathComponent("books_meta.json"),
                              offShelfReadRecordsDefaults: defaults)
        let books = (0..<100).map { i in
            var book = ReadingBook(title: "记录\(i)", contentFilename: "")
            book.isOnline = true
            book.lastOpenedDate = Date(timeIntervalSinceReferenceDate: Double(100 - i))
            return book
        }
        store.replaceBooksFromSync(books)
        store.waitForQueuedWrites()
        let start = ContinuousClock.now
        store.delete(bookIDs: Set(books.map(\.id)))
        let elapsed = start.duration(to: .now)
        store.waitForQueuedWrites()
        let history = try #require(defaults.string(forKey: OffShelfReadRecords.storageKey)
            .flatMap(OffShelfReadRecords.init(rawValue:)))
        print("HISTORY_SCALE count=100 updates=\(defaults.updates) main=\(elapsed)")
        #expect(defaults.updates == 1)
        #expect(history.records.map(\.title) == books.prefix(OffShelfReadRecords.limit).map(\.title))
    }

    private final class HistoryDefaults: UserDefaults {
        private(set) var updates = 0

        override func set(_ value: Any?, forKey defaultName: String) {
            if defaultName == OffShelfReadRecords.storageKey { updates += 1 }
            super.set(value, forKey: defaultName)
        }
    }

    @Test("混合批删同时清理关联版本，远程书仍在阅读记录里")
    func removeVersionsButKeepRemoteRecord() throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("books_meta.json")
        let store = BookStore(metadataFileURL: file)
        var parent = ReadingBook(title: "主版本", contentFilename: "")
        parent.isOnline = true
        var child = ReadingBook(title: "旧版本", contentFilename: "")
        child.isOnline = true
        child.isInBookshelf = false
        child.versionOf = parent.id
        var remote = ReadingBook(title: "远程", contentFilename: "remote.epub")
        remote.remoteSource = RemoteBookReference(
            connectionID: "test", entryID: "copy",
            format: RemoteLibraryFormat(url: URL(string: "https://remote.invalid/1.epub")!,
                                        fileExtension: "epub", mimeType: "application/epub+zip"))
        store.replaceBooksFromSync([parent, remote])
        store.saveReadingBook(child)
        store.waitForQueuedWrites()
        store.delete(bookIDs: [parent.id, remote.id])
        store.waitForQueuedWrites()
        let reopened = BookStore(metadataFileURL: file)
        #expect(reopened.books.isEmpty)
        #expect(reopened.readingRecord(id: child.id) == nil)
        #expect(reopened.readingRecord(id: remote.id)?.isInBookshelf == false)
    }

    @Test("a deleted book is gone from the shelf file without waiting for the debounce")
    func deletionIsWrittenAtOnce() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("BookDeletionPersistenceTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadataURL = directory.appendingPathComponent("books_meta.json")
        let store = BookStore(metadataFileURL: metadataURL)
        var kept = ReadingBook(title: "留下的書", author: "作者", source: "https://example.com/kept", contentFilename: "")
        kept.isOnline = true
        var deleted = ReadingBook(title: "刪掉的書", author: "作者", source: "https://example.com/deleted", contentFilename: "")
        deleted.isOnline = true
        store.replaceBooksFromSync([kept, deleted])
        store.waitForQueuedWrites()

        store.delete(bookId: deleted.id)
        // No flush: an app killed now never runs a pending debounced save.
        store.waitForQueuedWrites()

        let reopened = BookStore(metadataFileURL: metadataURL)
        #expect(reopened.readingBook(id: deleted.id) == nil)
        #expect(reopened.readingBook(id: kept.id) != nil)
    }
}
