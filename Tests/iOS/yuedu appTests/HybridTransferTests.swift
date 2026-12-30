import Foundation
import Testing
import CoreGraphics
@testable import yuedu_app

// 与同一内存服务端的其他测试共用串行套件，每个用例都独立构造临时备份。
extension WebDAVVersionedBackupTests {
    @MainActor
    @Suite(.serialized)
    struct HybridTransferTests {
        typealias Device = FolderSyncLibraryAdapterTests.Device
        private let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        private typealias Sample = SpanningTableFixture
        private let phrase = Sample.phrase
        private let dav = WebDAVVersionedBackupTests()
        private let fm = FileManager.default

        private func cleanup() {
            do { try fm.removeItem(at: root) }
            catch { Issue.record("清理合成备份失败：\(error)") }
        }

        private func local(_ device: Device) -> WebDAVProductionLocalData {
            WebDAVProductionLocalData(rss: RSSStore(storageDirectory: device.root.appendingPathComponent("rss")),
                bookStore: device.store, documentsDirectory: device.documents, fileOverrides: [.bookshelf: device.shelf],
                recoveryDirectory: device.root.appendingPathComponent("journal"))
        }

        private func verify(_ device: Device, id: UUID, cursor: Int, marks: Bool) async throws {
            await BookStore.queuedWritesLanded()
            let reopened = BookStore(metadataFileURL: device.shelf)
            let record = try #require(reopened.shelfRecord(id: id))
            let pos = try #require(JSONFileReadingPositionStore(baseURL: device.positions).loadSync(for: id.uuidString))
            try #require(pos == CoreTextReadingPosition(spineIndex: 0, charOffset: cursor))
            let engine = try await HybridEPUBTests().openFile(device.documents.appendingPathComponent(record.contentFilename))
            defer { engine.cancelPendingWork(cause: .readerTeardown) }
            let source = try #require(engine.chapterText(forSpine: 0))
            let text = source as NSString
            try #require(engine.choice(for: 0)?.isBrowser == true)
            try #require(text.range(of: "AFTER").location == Sample.after && text.range(of: "FINISH").location == Sample.finish)
            let offset = text.range(of: phrase, options: .backwards).location
            try #require(offset == Sample.lastParagraph && (cursor == offset + 3 || cursor == offset - 7))
            try #require(text.substring(with: NSRange(location: cursor - 3, length: 10)) == phrase)
            try #require(record.bookmarks.count == (marks ? 3 : 0))
            if marks {
                let pageMark = try #require(record.bookmarks.first(where: { $0.kind == .bookmark }))
                try #require(pageMark.position.charOffset == Sample.finish)
                for mark in record.bookmarks where mark.kind != .bookmark {
                    let annotation = try #require(mark.coreTextTextAnnotation)
                    let expected = mark.kind == .underline ? Sample.after : cursor - 3
                    try #require(annotation.range.location == expected && NSMaxRange(annotation.range) <= text.length)
                    try #require(text.substring(with: annotation.range) == mark.excerpt)
                    try #require(mark.note == "note-\(cursor)")
                }
            }
            for width in [320, 390] {
                if width == 390 { await engine.invalidateLayout(newSize: CGSize(width: width, height: 480)) }
                try #require(engine.chapterText(forSpine: 0) == source)
                for point in [pos] + record.bookmarks.map(\.position) {
                    let index = try #require(engine.pageIndex(for: point))
                    let start = try #require(engine.readingPosition(forPage: index))
                    let range = ReaderPageBookmarkRange.page(startingAt: start, in: engine)
                    try #require(range.contains(point))
                }
            }
        }

        private func export(_ device: Device, id: UUID, to stage: String, cursor: Int) async throws {
            var book = try #require(device.store.readingRecord(id: id))
            let previous = book.bookmarks
            func mark(_ kind: Bookmark.Kind, _ offset: Int, _ excerpt: String) -> Bookmark {
                Bookmark(chapterIndex: 0, chapterTitle: "", position: .init(spineIndex: 0, charOffset: offset),
                    length: (excerpt as NSString).length, kind: kind, note: "note-\(cursor)", excerpt: excerpt,
                    id: previous.first(where: { $0.kind == kind })?.id ?? UUID())
            }
            book.bookmarks = [mark(.bookmark, Sample.finish, ""), mark(.highlight, cursor - 3, phrase), mark(.underline, Sample.after, "AFTER")]
            device.store.saveReadingBook(book)
            await device.positionStore.save(.init(spineIndex: 0, charOffset: cursor), for: id.uuidString)
            try await verify(device, id: id, cursor: cursor, marks: true)
            let output = root.appendingPathComponent(stage)
            try fm.createDirectory(at: output, withIntermediateDirectories: false)
            let item = try await device.prepare(id)
            let snapshot = try FolderSyncDisk.publish([item], in: output)
            try #require(snapshot.books.first?.position?.charOffset == cursor)
            let server = output.appendingPathComponent("server.json")
            if stage == "A" {
                // 用未携带文件摘要的原始书架生成旧格式备份，仍走真实清单和上传流程。
                let books = try WebDAVManager.bookshelfBackupRecords(from: Data(contentsOf: device.shelf))
                try #require(books.count == 1 && books.first?.epubAssetSHA256 == nil)
                try await dav.exportShelf(FakeLocal([.bookshelf: try JSONEncoder().encode(books)]), to: server)
            } else {
                try await dav.exportShelf(local(device), to: server)
            }

        }

        private func stage(_ source: URL) throws -> FolderSyncPreparedBook {
            let staging = root.appendingPathComponent(UUID().uuidString)
            try fm.createDirectory(at: staging, withIntermediateDirectories: false)
            let inventory = try FolderSyncDisk.inventory(in: source)
            try #require(inventory.snapshots.count == 1 && inventory.pendingCount == 0)
            let items = try FolderSyncDisk.stage(inventory.snapshots[0], from: source, into: staging)
            try #require(items.count == 1)
            return items[0]
        }

        private func receive(_ name: String, cursor: Int) async throws -> (Device, UUID) {
            let input = root.appendingPathComponent(name)
            let item = try stage(input)
            let id = item.book.id
            let folder = try Device()
            defer { folder.cleanup() }
            let receipt = try await folder.restore(item)
            try #require(receipt.content == .imported && receipt.position == .applied)
            try await verify(folder, id: id, cursor: cursor, marks: false)
            let again = try await folder.restore(item)
            try #require(again.content == .alreadyMatching && again.position == .alreadyMatching)
            let readback = try await folder.prepare(id)
            try #require(readback.book == item.book)

            // 单测书架恢复：书文件在本机，精确位置只从 Folder Sync 写入。
            let shelf = try Device()
            try fm.copyItem(at: item.stagedURL, to: shelf.documents.appendingPathComponent("transfer.epub"))
            try await dav.importShelf(local(shelf), from: input.appendingPathComponent("server.json"), confirmedLegacy: name != "B", expectLegacy: name != "B")
            let book = try #require(shelf.store.shelfRecord(id: id))
            try #require(book.contentFilename == "transfer.epub" && book.bookmarks.count == 3)
            try #require(shelf.positionStore.loadSync(for: id.uuidString) == nil)
            let current = CoreTextReadingPosition(spineIndex: 0, charOffset: Sample.after)
            await shelf.positionStore.save(current, for: id.uuidString)
            let refused = try await shelf.restore(item)
            try #require(refused.content == .alreadyMatching && refused.position == .conflict)
            try #require(shelf.positionStore.loadSync(for: id.uuidString) == current)
            let accepted = try await shelf.restore(item, replacePosition: true)
            try #require(accepted.content == .alreadyMatching && accepted.position == .applied)
            try await verify(shelf, id: id, cursor: cursor, marks: true)

            return (shelf, id)
        }

        @Test func legacyWebDAVRequiresExplicitConfirmation() async throws {
            try await seedBackup("A")
            defer { cleanup() }
            let snapshot = root.appendingPathComponent("A")
            let server = snapshot.appendingPathComponent("server.json")
            let item = try stage(snapshot)
            let target = try Device()
            defer { target.cleanup() }
            try #require(!fm.fileExists(atPath: target.shelf.path))
            await #expect(throws: WebDAVBackupError.epubUnconfirmed) {
                try await dav.importShelf(local(target), from: server, expectLegacy: true)
            }
            #expect(!fm.fileExists(atPath: target.shelf.path))
            #expect(target.store.shelfRecord(id: item.book.id) == nil)
            try await dav.importShelf(local(target), from: server, confirmedLegacy: true, expectLegacy: true)
            let record = try #require(target.store.shelfRecord(id: item.book.id))
            #expect(record.epubAssetSHA256 == nil)
            let missing = await FolderSyncLibraryAdapter.unverifiedMissingEPUBs(
                [item.book], records: target.store.readingBooks, documentsDirectory: target.documents)
            #expect(missing == [record.id: record.contentFilename])
            let before = try Data(contentsOf: target.shelf)
            let refused = try await target.restore(item, replacePosition: true)
            #expect(refused.content == .conflict && refused.position == .none)
            #expect(try Data(contentsOf: target.shelf) == before)
            #expect(try fm.contentsOfDirectory(atPath: target.documents.path).isEmpty)
            #expect(target.positionStore.loadSync(for: item.book.id.uuidString) == nil)
            let result = try await FolderSyncLibraryAdapter.restore(item.book, stagedURL: item.stagedURL,
                store: target.store, confirmedLegacyFilename: missing[record.id],
                documentsDirectory: target.documents, positionStore: target.positionStore)
            #expect(result.content == .imported && result.position == .applied)
            try await verify(target, id: item.book.id, cursor: Sample.lastCursor, marks: true)
        }

        @Test func verifiedMismatchNeverReplacesLocalFileOrMarks() async throws {
            try await seedBackup("B")
            defer { cleanup() }
            let snapshot = root.appendingPathComponent("B")
            let item = try stage(snapshot)
            let id = item.book.id
            let target = try Device()
            defer { target.cleanup() }
            var entries = EPUBTestFixtures.proseSmoke().entries
            entries["OPS/chapter1.xhtml"] = Data(EPUBTestFixtures.xhtml(title: "Different", body: "<p>全然別の正文。</p>").utf8)
            let different = try await EPUBTestFixtures.makeArchive(entries: entries)
            let file = target.documents.appendingPathComponent("transfer.epub")
            try fm.copyItem(at: different, to: file)
            target.store.saveReadingBook(ReadingBook(id: id, title: "Local edition", source: "local_epub", contentFilename: file.lastPathComponent))
            await BookStore.queuedWritesLanded()
            let beforeShelf = try Data(contentsOf: target.shelf)
            let edition = try await FolderSyncLibraryAdapter.epubDigestIfPresent(file)
            #expect(edition != item.book.assetSHA256)
            let missing = await FolderSyncLibraryAdapter.unverifiedMissingEPUBs(
                [item.book], records: target.store.readingBooks, documentsDirectory: target.documents)
            #expect(missing.isEmpty)
            await #expect(throws: WebDAVBackupError.epubMismatch) {
                try await dav.importShelf(local(target), from: snapshot.appendingPathComponent("server.json"))
            }
            await #expect(throws: WebDAVBackupError.epubMismatch) {
                try await dav.importShelf(local(target), from: snapshot.appendingPathComponent("server.json"), confirmedLegacy: true)
            }
            let refused = try await FolderSyncLibraryAdapter.restore(item.book, stagedURL: item.stagedURL,
                store: target.store, replacePosition: true, documentsDirectory: target.documents, positionStore: target.positionStore)
            #expect(refused.content == .conflict && refused.position == .none)
            #expect(try Data(contentsOf: target.shelf) == beforeShelf)
            #expect(try await FolderSyncLibraryAdapter.epubDigestIfPresent(file) == edition)
            #expect(target.store.shelfRecord(id: id)?.contentFilename == file.lastPathComponent)
            #expect(target.store.shelfRecord(id: id)?.bookmarks == [])
        }

        @Test func changedEditionCannotInheritOrExportOldPosition() async throws {
            try await seedBackup("B")
            defer { cleanup() }
            let snapshot = root.appendingPathComponent("B")
            let original = try stage(snapshot)
            let id = original.book.id
            let target = try Device()
            defer { target.cleanup() }
            try await dav.importShelf(local(target), from: snapshot.appendingPathComponent("server.json"))
            let record = try #require(target.store.shelfRecord(id: id))
            try #require(record.epubAssetSHA256 == original.book.assetSHA256)
            let before = try Data(contentsOf: target.shelf)
            let other = try Device()
            defer { other.cleanup() }
            let different = try await EPUBTestFixtures.makeArchive(entries: EPUBTestFixtures.proseSmoke().entries)
            try fm.copyItem(at: different, to: other.documents.appendingPathComponent(record.contentFilename))
            other.store.saveReadingBook(ReadingBook(id: id, title: record.title, source: "local_epub", contentFilename: record.contentFilename))
            await other.positionStore.save(.init(spineIndex: 0, charOffset: 5), for: id.uuidString)
            let replacement = try await other.prepare(id)
            try #require(replacement.book.assetSHA256 != original.book.assetSHA256)
            let refused = try await FolderSyncLibraryAdapter.restore(replacement.book, stagedURL: replacement.stagedURL,
                store: target.store, replacePosition: true, confirmedLegacyFilename: record.contentFilename,
                documentsDirectory: target.documents, positionStore: target.positionStore)
            #expect(refused.content == .conflict && refused.position == .none)
            #expect(try fm.contentsOfDirectory(atPath: target.documents.path).isEmpty)
            #expect(target.positionStore.loadSync(for: id.uuidString) == nil)

            try fm.copyItem(at: different, to: target.documents.appendingPathComponent(record.contentFilename))
            await target.positionStore.save(.init(spineIndex: 0, charOffset: Sample.lastCursor), for: id.uuidString)
            await #expect(throws: WebDAVBackupError.epubMismatch) { try await local(target).export(.bookshelf) }
            await #expect(throws: FolderSyncLibraryError.checksumMismatch) { try await target.prepare(id) }
            #expect(try Data(contentsOf: target.shelf) == before)
            #expect(target.positionStore.loadSync(for: id.uuidString)?.charOffset == Sample.lastCursor)
        }

        @Test func fileAppearingDuringRestoreStopsPublication() async throws {
            try await seedBackup("B")
            defer { cleanup() }
            let snapshot = root.appendingPathComponent("B")
            let item = try stage(snapshot)
            let target = try Device()
            defer { target.cleanup() }
            let file = target.documents.appendingPathComponent("transfer.epub")
            let different = try await EPUBTestFixtures.makeArchive(entries: EPUBTestFixtures.proseSmoke().entries)
            var injected = local(target)
            injected.beforeStoreReload = {
                try FileManager.default.copyItem(at: different, to: file)
            }
            await #expect(throws: WebDAVBackupError.epubMismatch) {
                try await dav.importShelf(injected, from: snapshot.appendingPathComponent("server.json"))
            }
            #expect(target.store.shelfRecord(id: item.book.id) == nil)
            #expect(!fm.fileExists(atPath: target.shelf.path))
            #expect(try Data(contentsOf: file) == Data(contentsOf: different))
        }

        @Test func failedShelfPublicationRestoresOriginalBytesAndOwner() async throws {
            try await seedBackup("B")
            defer { cleanup() }
            let snapshot = root.appendingPathComponent("B")
            let archive = try stage(snapshot)
            let id = archive.book.id
            let target = try Device()
            defer { target.cleanup() }
            var old = ReadingBook(id: id, title: "Existing", source: "local_epub", contentFilename: "transfer.epub")
            old.bookmarks = [Bookmark(chapterIndex: 0, chapterTitle: "", position: .chapterStart(0), excerpt: "keep")]
            try fm.copyItem(at: archive.stagedURL, to: target.documents.appendingPathComponent(old.contentFilename))
            target.store.saveReadingBook(old)
            await target.positionStore.save(.init(spineIndex: 0, charOffset: Sample.lastCursor), for: id.uuidString)
            await BookStore.queuedWritesLanded()
            let beforeShelf = try Data(contentsOf: target.shelf)
            var injected = local(target)
            injected.afterCategoryWrite = { category in
                if category == .bookshelf { throw CocoaError(.fileWriteUnknown) }
            }
            do {
                try await dav.importShelf(injected, from: snapshot.appendingPathComponent("server.json"))
                Issue.record("expected injected post-write failure")
            } catch let error as CocoaError {
                #expect(error.code == .fileWriteUnknown)
            } catch {
                Issue.record("unexpected restore error: \(error)")
            }
            #expect(try Data(contentsOf: target.shelf) == beforeShelf)
            let restoredRecord = try #require(target.store.shelfRecord(id: old.id))
            #expect(restoredRecord.contentFilename == old.contentFilename && restoredRecord.bookmarks == old.bookmarks)
            #expect(target.positionStore.loadSync(for: old.id.uuidString) == .init(spineIndex: 0, charOffset: Sample.lastCursor))
            let engine = try await HybridEPUBTests().openFile(target.documents.appendingPathComponent(old.contentFilename))
            defer { engine.cancelPendingWork(cause: .readerTeardown) }
            #expect(engine.choice(for: 0)?.isBrowser == true)
            #expect((engine.chapterText(forSpine: 0) as? NSString)?.range(of: "FINISH").location == Sample.finish)
            #expect(try fm.contentsOfDirectory(atPath: target.documents.path) == [old.contentFilename])
        }

        private func seedBackup(_ name: String) async throws {
            let source = try Device()
            defer { source.cleanup() }
            let id = UUID()
            var entries = EPUBTestFixtures.proseSmoke().entries
            let body = Sample.body
            entries["OPS/chapter1.xhtml"] = Data(EPUBTestFixtures.xhtml(title: "排版对照", body: body).utf8)
            let archive = try await EPUBTestFixtures.makeArchive(entries: entries)
            try fm.copyItem(at: archive, to: source.documents.appendingPathComponent("transfer.epub"))
            source.store.saveReadingBook(ReadingBook(id: id, title: "Test", source: "local_epub", contentFilename: "transfer.epub"))
            try fm.createDirectory(at: root, withIntermediateDirectories: false)
            try await export(source, id: id, to: name, cursor: Sample.lastCursor)
        }

        @Test("旧格式恢复后再次导出，提交前后均可重开书架和恢复标记")
        func journalRoundTrip() async throws {
            try await seedBackup("A")
            defer { cleanup() }
            let (device, id) = try await receive("A", cursor: Sample.lastCursor)
            defer { device.cleanup() }
            let before = try Data(contentsOf: device.shelf)
            try await export(device, id: id, to: "B", cursor: Sample.previousCursor)
            let after = try Data(contentsOf: device.shelf)
            try #require(before != after)
            // 用两份真实书架停在提交点两侧，分别用新的日志实例恢复。
            for committed in [false, true] {
                let dir = root.appendingPathComponent(committed ? "committed" : "pending")
                try fm.createDirectory(at: dir, withIntermediateDirectories: false)
                let shelf = dir.appendingPathComponent("shelf.json")
                try before.write(to: shelf, options: .withoutOverwriting)
                try (committed ? after : before).write(to: dir.appendingPathComponent("expected"), options: .withoutOverwriting)
                let journal = WebDAVRestoreJournal(directory: dir.appendingPathComponent("journal"))
                let token = try await journal.begin(targets: [.bookshelf: shelf])
                try after.write(to: shelf, options: .atomic)
                if committed { try await journal.commit(token) }
            }
            let (restored, _) = try await receive("B", cursor: Sample.previousCursor)
            defer { restored.cleanup() }
            let original = try stage(root.appendingPathComponent("A"))
            for committed in [false, true] {
                let dir = root.appendingPathComponent(committed ? "committed" : "pending")
                let shelf = dir.appendingPathComponent("shelf.json")
                let journal = WebDAVRestoreJournal(directory: dir.appendingPathComponent("journal"))
                let expected = try Data(contentsOf: dir.appendingPathComponent("expected"))
                let before = try Data(contentsOf: shelf)
                try #require((before == expected) == committed)
                let recovered = try await journal.recover(targets: [.bookshelf: shelf])
                #expect(recovered == !committed)
                let retry = try await journal.recover(targets: [.bookshelf: shelf])
                #expect(!retry)
                #expect(try Data(contentsOf: shelf) == expected)
                let store = BookStore(metadataFileURL: shelf)
                let book = try #require(store.shelfRecord(id: original.book.id))
                #expect(book.epubAssetSHA256 == original.book.assetSHA256)
                #expect(book.bookmarks.count == 3)
                let mark = try #require(book.bookmarks.first { $0.kind == .highlight })
                #expect(mark.note == (committed ? "note-\(Sample.previousCursor)" : "note-\(Sample.lastCursor)"))

            }
        }

        @Test("书架和文件两种恢复顺序均保留位置及批注", arguments: [false, true])
        func restoreBothOrders(legacy: Bool) async throws {
            let name = legacy ? "A" : "B"
            try await seedBackup(name)
            defer { cleanup() }
            try await checkBothOrders(input: root.appendingPathComponent(name), legacy: legacy)
        }

        private func checkBothOrders(input: URL, legacy: Bool) async throws {
            let item = try stage(input)
            let id = item.book.id
            let server = input.appendingPathComponent("server.json")
            for folderFirst in [true, false] {
                let target = try Device()
                defer { target.cleanup() }
                if !folderFirst { try await dav.importShelf(local(target), from: server, confirmedLegacy: legacy, expectLegacy: legacy) }
                let receipt = try await FolderSyncLibraryAdapter.restore(item.book, stagedURL: item.stagedURL, store: target.store,
                    confirmedLegacyFilename: legacy ? "transfer.epub" : nil, documentsDirectory: target.documents, positionStore: target.positionStore)
                if folderFirst { try await dav.importShelf(local(target), from: server, confirmedLegacy: legacy, expectLegacy: legacy) }
                await BookStore.queuedWritesLanded()
                let reopened = BookStore(metadataFileURL: target.shelf)
                let book = try #require(reopened.shelfRecord(id: id))
                let file = target.documents.appendingPathComponent(book.contentFilename)
                let exists = fm.fileExists(atPath: file.path)
                let count = try fm.contentsOfDirectory(atPath: target.documents.path).count
                let cursor = target.positionStore.loadSync(for: id.uuidString)?.charOffset ?? -1

                #expect(exists && cursor == Sample.lastCursor && book.bookmarks.count == 3)
                #expect(receipt.content == .imported && count == 1)
                #expect(book.epubAssetSHA256 == item.book.assetSHA256)
                let again = try await target.restore(item)
                #expect(again.content == .alreadyMatching && again.position == .alreadyMatching)
                if exists { try await verify(target, id: id, cursor: Sample.lastCursor, marks: true) }
            }
        }
    }
}
