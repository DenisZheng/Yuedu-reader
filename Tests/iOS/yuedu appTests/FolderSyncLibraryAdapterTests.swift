import Foundation
import Testing
import UIKit
@testable import yuedu_app

@Suite("Folder sync local library", .serialized)
@MainActor
struct FolderSyncLibraryAdapterTests {
    @MainActor private struct Device {
        let root: URL
        let documents: URL
        let staging: URL
        let shelf: URL
        let positions: URL
        let store: BookStore
        let positionStore: JSONFileReadingPositionStore

        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            documents = root.appendingPathComponent("books", isDirectory: true)
            staging = root.appendingPathComponent("stage", isDirectory: true)
            shelf = root.appendingPathComponent("shelf.json")
            positions = root.appendingPathComponent("positions", isDirectory: true)
            for dir in [documents, staging, positions] {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            }
            store = BookStore(metadataFileURL: shelf)
            positionStore = JSONFileReadingPositionStore(baseURL: positions)
        }

        func add(_ id: UUID, text: String, name: String = "book.txt") throws {
            try Data(text.utf8).write(to: documents.appendingPathComponent(name))
            store.saveReadingBook(ReadingBook(id: id, title: "测试书", author: "示例", contentFilename: name))
        }

        func prepare(_ id: UUID) async throws -> FolderSyncPreparedBook {
            try await FolderSyncLibraryAdapter.prepareExport(bookID: id, store: store, stagingDirectory: staging,
                                                              documentsDirectory: documents, positionStore: positionStore)
        }

        func restore(_ item: FolderSyncPreparedBook, replacePosition: Bool = false) async throws -> FolderSyncRestoreResult {
            try await FolderSyncLibraryAdapter.restore(item.book, stagedURL: item.stagedURL, store: store,
                                                        replacePosition: replacePosition,
                                                        documentsDirectory: documents, positionStore: positionStore)
        }

        func cleanup() {
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test("Restore TXT bytes and UUID, retain unrelated shelf, defer unverified position")
    func roundTrip() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID(), unrelated = UUID()
        try source.add(id, text: "ALPHA")
        let position = CoreTextReadingPosition(spineIndex: 0, charOffset: 2)
        await source.positionStore.save(position, for: id.uuidString)
        try target.add(unrelated, text: "Other book")
        let prepared = try await source.prepare(id)
        let receipt = try await target.restore(prepared)
        #expect(receipt.content == .imported)
        #expect(receipt.position == .txtCoordinatesUnverified)
        #expect(prepared.book.position?.position == position)
        #expect(target.store.recordIDs == [id, unrelated])
        let saved = try #require(target.store.shelfRecord(id: id))
        #expect(try Data(contentsOf: target.documents.appendingPathComponent(saved.contentFilename)) == Data("ALPHA".utf8))
        #expect(try target.positionStore.folderSyncItem(bookID: id) == nil)
        let reopened = BookStore(metadataFileURL: target.shelf)
        #expect(reopened.recordIDs == [id, unrelated])
        #expect(reopened.shelfRecord(id: id)?.contentFilename == saved.contentFilename)
        let repeated = try await target.restore(prepared)
        #expect(repeated.content == .alreadyMatching)
        #expect(repeated.position == .txtCoordinatesUnverified)
        #expect(try target.positionStore.folderSyncItem(bookID: id) == nil)
        #expect(target.store.recordIDs == [id, unrelated])
    }

    @Test("Equal-length externally edited asset produces a new digest; wrong local bytes never replaced")
    func sameLengthConflict() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID()
        try source.add(id, text: "ALPHA")
        let first = try await source.prepare(id)
        try Data("BRAVO".utf8).write(to: source.documents.appendingPathComponent("book.txt"))
        let second = try await source.prepare(id)
        #expect(first.book.byteCount == second.book.byteCount)
        #expect(first.book.assetSHA256 != second.book.assetSHA256)
        try target.add(id, text: "ALPHA")
        await target.positionStore.save(.chapterStart(1), for: id.uuidString)
        let result = try await target.restore(second, replacePosition: true)
        #expect(result.content == .conflict)
        #expect(result.position == .none)
        #expect(try Data(contentsOf: target.documents.appendingPathComponent("book.txt")) == Data("ALPHA".utf8))
        #expect(target.positionStore.loadSync(for: id.uuidString) == .chapterStart(1))
    }

    @Test("Compatible EPUB position replacement requires explicit opt-in")
    func positionReplacement() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let archive = try await EPUBTestFixtures.makeArchive(entries: EPUBTestFixtures.proseSmoke().entries)
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        let id = UUID()
        for device in [source, target] {
            try FileManager.default.copyItem(at: archive, to: device.documents.appendingPathComponent("fixture.epub"))
            device.store.saveReadingBook(ReadingBook(id: id, title: "Prose", source: "local_epub", contentFilename: "fixture.epub"))
        }
        let remote = CoreTextReadingPosition(spineIndex: 0, charOffset: 3)
        let local = CoreTextReadingPosition(spineIndex: 0, charOffset: 5)
        await source.positionStore.save(remote, for: id.uuidString)
        await target.positionStore.save(local, for: id.uuidString)
        let prepared = try await source.prepare(id)
        let refused = try await target.restore(prepared)
        #expect(refused.content == .alreadyMatching)
        #expect(refused.position == .conflict)
        #expect(target.positionStore.loadSync(for: id.uuidString) == local)
        let approved = try await target.restore(prepared, replacePosition: true)
        #expect(approved.position == .applied)
        #expect(target.positionStore.loadSync(for: id.uuidString) == remote)
    }

    private func render(_ indexes: [TXTMappedChapterIndex], _ file: TXTMappedTextFile, at index: Int) async throws -> NSString {
        try await TXTLazyAttributedStringBuilder(mappedTextFile: file, chapterIndexes: indexes)
            .buildChapter(at: index, settings: EPUBTestFixtures.renderSettings(),
                          themeTextColor: .label, themeBackgroundColor: .systemBackground)
            .attributedString.string as NSString
    }

    @Test("Unstamped TXT marker is deferred on a fresh receiver even under matching rules", arguments: [false, true])
    func txtMarkerDeferredOnFreshReceiver(changeRules: Bool) async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID()
        defer {
            TXTChapterParser.deleteCachedIndexes(bookId: id)
            try? FileManager.default.removeItem(at: StorageLocations.readingPosition
                .appendingPathComponent("\(id.uuidString).txt-reindex.json"))
        }

        // Same two-chapter/numbered-section fixture used by TXTChapterRuleTests.
        // A reader using the app rules saves 標記2-2 in spine 1; the numbered rule
        // moves the exact paragraph to spine 5 without changing a single asset byte.
        let body = TXTChapterRuleTests.body
        func section(_ chapter: Int, _ number: Int) -> String {
            "\(number)、第\(chapter)章第\(number)節\n" + body + "　標記\(chapter)-\(number)在這裡。\n" + body
        }
        let text = (1...2).map { chapter in
            "第\(chapter)章 大章\n" + (1...3).map { section(chapter, $0) }.joined()
        }.joined()
        try source.add(id, text: text)
        let file = try TXTFileReader.readMappedTextFile(url: source.documents.appendingPathComponent("book.txt"))
        let oldRules = TXTTocRuleSet(rules: TXTChapterRuleTests.appRules)
        let numbered = TXTTocRule(id: 99, name: "數字", chapterRule: "^\\d{1,4}、.{1,30}$")
        let receiverRules = changeRules ? TXTTocRuleSet(rules: [numbered] + TXTChapterRuleTests.appRules) : oldRules
        let oldIndexes = TXTChapterParser.parseMappedChapterIndexes(file, bookTitle: "测试书", rules: oldRules)
        #expect(oldIndexes.count == 2)
        let oldRendered = try await render(oldIndexes, file, at: 1)
        let marker = oldRendered.range(of: "標記2-2")
        try #require(marker.location != NSNotFound)
        let sourcePosition = CoreTextReadingPosition(spineIndex: 1, charOffset: marker.location)
        // The actual store's V1 save has no association with oldIndexes.
        await source.positionStore.save(sourcePosition, for: id.uuidString)
        let prepared = try await source.prepare(id)
        #expect(prepared.book.position?.position == sourcePosition)

        let receipt = try await target.restore(prepared, replacePosition: true)
        #expect(receipt.content == .imported)
        #expect(receipt.position == .txtCoordinatesUnverified)
        #expect(try target.positionStore.folderSyncItem(bookID: id) == nil)
        let record = try #require(target.store.shelfRecord(id: id))
        let targetURL = target.documents.appendingPathComponent(record.contentFilename)
        #expect(try Data(contentsOf: targetURL) == file.data)

        // The receiver is fresh: no old/published source index has been transferred.
        let preparation = try TXTReaderPreparationService.prepare(
            url: targetURL, bookId: id, bookTitle: record.title, ruleSet: receiverRules
        )
        #expect(preparation.cachedChapterIndexes == nil)
        #expect(preparation.previousChapterIndexes == nil)
        let receiverIndex = TXTReaderPreparationService.buildChapterIndexes(for: preparation)
        let targetSpine = changeRules ? 5 : 1
        #expect(receiverIndex.count == (changeRules ? 7 : 2))
        let targetRendered = try await render(receiverIndex, preparation.mappedTextFile, at: targetSpine)
        let targetMarker = targetRendered.range(of: "標記2-2")
        try #require(targetMarker.location != NSNotFound)

        // Reproduce the former unsafe V1 behaviour in this disposable receiver:
        // a raw position with no source cache makes the real first-open service
        // reject the book. The guarded adapter did not write that file.
        await target.positionStore.save(sourcePosition, for: id.uuidString)
        do {
            _ = try await TXTReaderIndexMigrationService.complete(
                preparation, store: target.store, positions: target.positionStore,
                settings: EPUBTestFixtures.renderSettings()
            )
            Issue.record("A fresh TXT receiver with an unstamped position unexpectedly opened")
        } catch TXTLocationMigration.Failure.missingSourceIdentity {
            // Expected: the actual reader cannot infer the historical index.
        }
        let positionURL = target.positions.appendingPathComponent(id.uuidString + ".json")
        try FileManager.default.removeItem(at: positionURL)

        // With the safe receipt, first open can publish the receiver's normal
        // index. This is parser/index-service coverage, not a signed-device UI launch.
        let opened = try await TXTReaderIndexMigrationService.complete(
            preparation, store: target.store, positions: target.positionStore,
            settings: EPUBTestFixtures.renderSettings()
        )
        #expect(opened.indexes == receiverIndex)
        #expect(opened.restoredPosition == nil)
        #expect(try target.positionStore.folderSyncItem(bookID: id) == nil)

        // Even a plausible index and explicit overwrite cannot prove the
        // source record's historical association with its chapter map.
        let localPosition = CoreTextReadingPosition(spineIndex: targetSpine, charOffset: targetMarker.location)
        await target.positionStore.save(localPosition, for: id.uuidString)
        let localBytes = try Data(contentsOf: positionURL)
        for replace in [false, true] {
            let repeated = try await target.restore(prepared, replacePosition: replace)
            #expect(repeated.content == .alreadyMatching)
            #expect(repeated.position == .txtCoordinatesUnverified)
            #expect(try Data(contentsOf: positionURL) == localBytes)
        }
        #expect(source.positionStore.loadSync(for: id.uuidString) == sourcePosition)
    }

    @Test("Equal chapter counts with different byte boundaries cannot authenticate a TXT position")
    func sameCountDifferentBoundaries() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID()
        let body = TXTChapterRuleTests.body
        let text = body + "甲一\n" + body + "乙一\n" + body + "甲二\n" + body + "乙二\n" + body
        let file = TXTMappedTextFile(data: Data(text.utf8), encoding: .utf8)
        let leftRules = TXTTocRuleSet(rules: [TXTTocRule(id: 98, name: "甲", chapterRule: "^甲.{1,10}$")])
        let rightRules = TXTTocRuleSet(rules: [TXTTocRule(id: 99, name: "乙", chapterRule: "^乙.{1,10}$")])
        let left = TXTChapterParser.parseMappedChapterIndexes(file, bookTitle: "测试书", rules: leftRules)
        let right = TXTChapterParser.parseMappedChapterIndexes(file, bookTitle: "测试书", rules: rightRules)
        #expect(left.count == right.count)
        #expect(left.map(\.byteRange) != right.map(\.byteRange))
        try source.add(id, text: text)
        try target.add(id, text: text)
        let sourcePosition = CoreTextReadingPosition(spineIndex: 1, charOffset: 0)
        await source.positionStore.save(sourcePosition, for: id.uuidString)
        let prepared = try await source.prepare(id)
        await target.positionStore.save(.chapterStart(2), for: id.uuidString)
        let localURL = target.positions.appendingPathComponent(id.uuidString + ".json")
        let localBytes = try Data(contentsOf: localURL)
        let receipt = try await target.restore(prepared, replacePosition: true)
        #expect(receipt.content == .alreadyMatching)
        #expect(receipt.position == .txtCoordinatesUnverified)
        #expect(try Data(contentsOf: localURL) == localBytes)
    }

    @Test("A delayed reader owner blocks folder progress replacement until its pending save completes")
    func activeReaderDefersRestore() async throws {
        let device = try Device(), otherDevice = try Device()
        defer { device.cleanup(); otherDevice.cleanup() }
        let id = UUID()
        let otherBook = UUID()
        let old = CoreTextReadingPosition(spineIndex: 0, charOffset: 20)
        let remote = CoreTextReadingPosition(spineIndex: 0, charOffset: 90)
        let next = CoreTextReadingPosition(spineIndex: 0, charOffset: 100)
        await device.positionStore.save(old, for: id.uuidString)
        let incoming = ReadingPositionSyncItem(bookId: id.uuidString, position: remote, countsPictures: true)
        let matchingOther = ReadingPositionSyncItem(bookId: otherBook.uuidString, position: remote, countsPictures: true)
        // A second store instance is how the folder adapter accesses the same files.
        let restoreStore = JSONFileReadingPositionStore(baseURL: device.positions)
        var readerLease: JSONFileReadingPositionStore.ReaderLease? = device.positionStore.retainReaderLease(for: id.uuidString)
        // Deterministic barrier models a captured old location whose task outlives
        // its ReaderNavigator, not a timing/sleep-based reproduction.
        let (release, signal) = AsyncStream<Void>.makeStream()
        var delayed: Task<Void, Never>? = Task { [lease = readerLease] in
            defer { withExtendedLifetime(lease) {} }
            for await _ in release { break }
            await device.positionStore.save(old, for: id.uuidString)
        }
        readerLease = nil // navigator closed, pending task still owns the lease
        #expect(restoreStore.restoreFolderSyncItem(incoming, bookID: id, replaceExisting: true) == .activeReader)
        #expect(restoreStore.loadSync(for: id.uuidString) == old)
        #expect(restoreStore.restoreFolderSyncItem(matchingOther, bookID: otherBook) == .applied)
        #expect(otherDevice.positionStore.restoreFolderSyncItem(incoming, bookID: id) == .applied)
        signal.yield(())
        signal.finish()
        await delayed?.value
        delayed = nil
        #expect(restoreStore.restoreFolderSyncItem(incoming, bookID: id, replaceExisting: true) == .applied)
        #expect(restoreStore.loadSync(for: id.uuidString) == remote)
        // A new legitimate user navigation is not prevented after restoration.
        await device.positionStore.save(next, for: id.uuidString)
        #expect(restoreStore.loadSync(for: id.uuidString) == next)
    }

    @Test("The actual text reader navigator holds the folder-restore lease while open")
    func navigatorOwnsRestoreLease() async throws {
        let device = try Device()
        defer { device.cleanup() }
        let id = UUID()
        let old = CoreTextReadingPosition(spineIndex: 0, charOffset: 20)
        let remote = CoreTextReadingPosition(spineIndex: 0, charOffset: 90)
        await device.positionStore.save(old, for: id.uuidString)
        let incoming = ReadingPositionSyncItem(bookId: id.uuidString, position: remote, countsPictures: true)
        let appearance = ReaderAppearance(
            theme: .sepia, fontSize: 18, lineHeightMultiple: 1.4, lineSpacing: 2,
            paragraphSpacing: 6, letterSpacing: 0, marginH: 24, marginV: 28,
            footerHeight: 20, writingMode: .horizontal
        )
        var navigator: ReaderNavigator? = ReaderNavigator(
            initialState: ReaderPresentationState(
                location: ReaderLocation(old, source: .restored),
                direction: .ltr, spreadMode: .singlePage,
                viewportSize: CGSize(width: 320, height: 480), appearance: appearance, pagingStyle: .slide
            ),
            positionStore: device.positionStore, bookId: id.uuidString
        )
        let restoreStore = JSONFileReadingPositionStore(baseURL: device.positions)
        #expect(restoreStore.restoreFolderSyncItem(incoming, bookID: id, replaceExisting: true) == .activeReader)
        #expect(restoreStore.loadSync(for: id.uuidString) == old)
        await navigator?.flush()
        navigator = nil
        #expect(restoreStore.restoreFolderSyncItem(incoming, bookID: id, replaceExisting: true) == .applied)
        #expect(restoreStore.loadSync(for: id.uuidString) == remote)
    }

    @Test("Corrupt or incompatible position is not overwritten, even with opt-in")
    func positionFailures() throws {
        let device = try Device()
        defer { device.cleanup() }
        let id = UUID()
        let incoming = ReadingPositionSyncItem(bookId: id.uuidString, position: .chapterStart(1), countsPictures: true)
        var incompatible = incoming
        incompatible.textVersion = 2
        #expect(device.positionStore.restoreFolderSyncItem(incompatible, bookID: id, replaceExisting: true) == .incompatibleVersion)
        let damaged = Data("not position JSON".utf8)
        let url = device.positions.appendingPathComponent(id.uuidString + ".json")
        try damaged.write(to: url)
        #expect(device.positionStore.restoreFolderSyncItem(incoming, bookID: id, replaceExisting: true) == .writeFailed)
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test("Ordinary EPUB round trip opens a real reflowable publication")
    func epubRoundTrip() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let archive = try await EPUBTestFixtures.makeArchive(entries: EPUBTestFixtures.proseSmoke().entries)
        defer { try? FileManager.default.removeItem(at: archive.deletingLastPathComponent()) }
        let id = UUID()
        try FileManager.default.copyItem(at: archive, to: source.documents.appendingPathComponent("fixture.epub"))
        source.store.saveReadingBook(ReadingBook(id: id, title: "Prose", source: "local_epub", contentFilename: "fixture.epub"))
        await source.positionStore.save(.chapterStart(0), for: id.uuidString)
        let item = try await source.prepare(id)
        let result = try await target.restore(item)
        #expect(result.content == .imported)
        #expect(result.position == .applied)
        let restored = try #require(target.store.shelfRecord(id: id))
        let url = target.documents.appendingPathComponent(restored.contentFilename)
        #expect(try Data(contentsOf: url) == Data(contentsOf: archive))
        let publication = try await PublicationSession.open(sourceURL: url)
        #expect(publication.layoutMode != .prePaginated)
        #expect(!publication.chapters.isEmpty)
    }

    @Test("Portable metadata has no source, login, runtime or local filename fields")
    func minimalSchema() async throws {
        let source = try Device()
        defer { source.cleanup() }
        let id = UUID()
        try source.add(id, text: "ALPHA", name: "not-exported-local-path.txt")
        var book = try #require(source.store.shelfRecord(id: id))
        book.runtimeVariables = ["X-Api-Key": "synthetic-private-marker"]
        book.coverUrl = "https://example.invalid/?token=synthetic-private-marker"
        source.store.saveReadingBook(book)
        let item = try await source.prepare(id)
        let data = try JSONEncoder().encode(item.book)
        let decoded = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(Set(decoded.keys) == ["id", "title", "author", "suffix", "assetSHA256", "byteCount"])
        #expect(!String(decoding: data, as: UTF8.self).contains("synthetic-private-marker"))
        #expect(!String(decoding: data, as: UTF8.self).contains("not-exported-local-path"))
    }

    @Test("Verify the staged bytes, including a stage changed after export")
    func changedStageCannotImport() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID()
        try source.add(id, text: "ALPHA")
        let prepared = try await source.prepare(id)
        try Data("BRAVO".utf8).write(to: prepared.stagedURL)
        await #expect(throws: FolderSyncLibraryError.self) {
            _ = try await target.restore(prepared)
        }
        #expect(!target.store.recordIDs.contains(id))
        #expect(try FileManager.default.contentsOfDirectory(atPath: target.documents.path).isEmpty)
    }
}
