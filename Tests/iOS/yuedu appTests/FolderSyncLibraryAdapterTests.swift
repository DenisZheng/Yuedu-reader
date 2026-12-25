import Foundation
import Testing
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

    @Test("Restore a selected book, preserve UUID, retain unrelated shelf and exact paragraph position")
    func roundTrip() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID(), unrelated = UUID()
        try source.add(id, text: "ALPHA")
        let position = CoreTextReadingPosition(spineIndex: 1, charOffset: 2)
        await source.positionStore.save(position, for: id.uuidString)
        try target.add(unrelated, text: "Other book")
        let prepared = try await source.prepare(id)
        let receipt = try await target.restore(prepared)
        #expect(receipt.content == .imported)
        #expect(receipt.position == .applied)
        #expect(target.store.recordIDs == [id, unrelated])
        let saved = try #require(target.store.shelfRecord(id: id))
        #expect(try Data(contentsOf: target.documents.appendingPathComponent(saved.contentFilename)) == Data("ALPHA".utf8))
        #expect(target.positionStore.loadSync(for: id.uuidString) == position)
        let reopened = BookStore(metadataFileURL: target.shelf)
        #expect(reopened.recordIDs == [id, unrelated])
        #expect(reopened.shelfRecord(id: id)?.contentFilename == saved.contentFilename)
        let repeated = try await target.restore(prepared)
        #expect(repeated.content == .alreadyMatching)
        #expect(repeated.position == .alreadyMatching)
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

    @Test("Remote position replacement requires explicit opt-in")
    func positionReplacement() async throws {
        let source = try Device(), target = try Device()
        defer { source.cleanup(); target.cleanup() }
        let id = UUID()
        try source.add(id, text: "ALPHA")
        try target.add(id, text: "ALPHA")
        let remote = CoreTextReadingPosition(spineIndex: 2, charOffset: 3)
        let local = CoreTextReadingPosition(spineIndex: 4, charOffset: 5)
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
