import CryptoKit
import Foundation
import Testing
@testable import yuedu_app

@Suite("Independent Files folder transport")
struct FolderSyncTransportTests {
    private func directory() throws -> URL { try FolderSyncDisk.stagingDirectory() }

    private func prepared(_ bytes: String, id: UUID = UUID(), in directory: URL) throws -> FolderSyncPreparedBook {
        let data = Data(bytes.utf8)
        let file = directory.appendingPathComponent(UUID().uuidString)
        try data.write(to: file)
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let book = FolderSyncBook(id: id, title: "Fixture", author: "Test", suffix: "txt", assetSHA256: digest, byteCount: data.count, position: nil)
        return FolderSyncPreparedBook(book: book, stagedURL: file)
    }

    @Test("Same-name equal-length revisions remain separate immutable snapshots")
    func independentSnapshots() throws {
        let root = try directory(), staging = try directory(), restore = try directory()
        defer { [root, staging, restore].forEach(FolderSyncDisk.removeStaging) }
        let sentinel = root.appendingPathComponent("unrelated.txt")
        try Data("untouched".utf8).write(to: sentinel)
        #expect(try FolderSyncDisk.inventory(in: root).snapshots.isEmpty)
        let id = UUID()
        let first = try FolderSyncDisk.publish([prepared("ALPHA", id: id, in: staging)], in: root)
        let second = try FolderSyncDisk.publish([prepared("BRAVO", id: id, in: staging)], in: root)
        #expect(first.id != second.id)
        #expect(first.books[0].assetSHA256 != second.books[0].assetSHA256)
        #expect(try FolderSyncDisk.inventory(in: root).snapshots.count == 2)
        let copies = try FolderSyncDisk.stage(first, from: root, into: restore)
        #expect(try Data(contentsOf: copies[0].stagedURL) == Data("ALPHA".utf8))
        #expect(try Data(contentsOf: sentinel) == Data("untouched".utf8))
    }

    @Test("Manifest visible before asset or equal-length tampering cannot restore")
    func missingAndChangedBytes() throws {
        let root = try directory(), staging = try directory(), restore = try directory()
        defer { [root, staging, restore].forEach(FolderSyncDisk.removeStaging) }
        let manifest = try FolderSyncDisk.publish([prepared("ALPHA", in: staging)], in: root)
        let folder = root.appendingPathComponent(FolderSyncDisk.namespace).appendingPathComponent(manifest.id.uuidString)
        let file = folder.appendingPathComponent(FolderSyncDisk.assetName(manifest.books[0]))
        try Data("BRAVO".utf8).write(to: file)
        #expect(throws: (any Error).self) { try FolderSyncDisk.stage(manifest, from: root, into: restore) }
        try FileManager.default.removeItem(at: file)
        #expect(throws: (any Error).self) { try FolderSyncDisk.stage(manifest, from: root, into: restore) }
        #expect(try FolderSyncDisk.inventory(in: root).snapshots.count == 1, "A visible manifest does not prove payload readiness")
    }

    @Test("Newer genuinely different manifest blocks publication without removing previous version")
    func newerFormat() throws {
        let root = try directory(), staging = try directory()
        defer { [root, staging].forEach(FolderSyncDisk.removeStaging) }
        let item = try prepared("ALPHA", in: staging)
        let manifest = try FolderSyncDisk.publish([item], in: root)
        let namespace = root.appendingPathComponent(FolderSyncDisk.namespace)
        let future = namespace.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: future, withIntermediateDirectories: false)
        let bytes = Data(#"{"format":2,"newPayload":{"newCategory":"unrecognized"}}"#.utf8)
        let file = future.appendingPathComponent("manifest.json")
        try bytes.write(to: file)
        let inventory = try FolderSyncDisk.inventory(in: root)
        #expect(inventory.hasNewerFormat)
        #expect(inventory.snapshots == [manifest])
        let before = try FileManager.default.contentsOfDirectory(atPath: namespace.path).sorted()
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([item], in: root) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: namespace.path).sorted() == before)
        #expect(try Data(contentsOf: file) == bytes)
    }

    @Test("Incomplete and malformed entries cannot bootstrap an empty folder")
    func pendingNotEmpty() throws {
        let root = try directory(), staging = try directory()
        defer { [root, staging].forEach(FolderSyncDisk.removeStaging) }
        let item = try prepared("ALPHA", in: staging)
        _ = try FolderSyncDisk.publish([item], in: root)
        let namespace = root.appendingPathComponent(FolderSyncDisk.namespace)
        let pending = namespace.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
        #expect(try FolderSyncDisk.inventory(in: root).pendingCount == 1)
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([item], in: root) }
        try Data("not json".utf8).write(to: pending.appendingPathComponent("manifest.json"))
        #expect(try FolderSyncDisk.inventory(in: root).pendingCount == 1)
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([item], in: root) }
    }

    @Test("Unsafe suffix, duplicate book identity and digest mismatch refuse publication")
    func invalidMetadata() throws {
        let root = try directory(), staging = try directory()
        defer { [root, staging].forEach(FolderSyncDisk.removeStaging) }
        let item = try prepared("ALPHA", in: staging)
        var invalid = item.book
        invalid.suffix = "../../wrong"
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([.init(book: invalid, stagedURL: item.stagedURL)], in: root) }
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([item, item], in: root) }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        try Data("BRAVO".utf8).write(to: item.stagedURL)
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([item], in: root) }
        let inventory = try FolderSyncDisk.inventory(in: root)
        #expect(inventory.snapshots.isEmpty)
        #expect(inventory.pendingCount == 0)
        #expect(inventory.draftCount == 1)
    }

    @Test("Interrupted draft cannot restore or strand future exports; foreign draft stays intact")
    func interruptedPublication() throws {
        let root = try directory(), staging = try directory(), restore = try directory()
        defer { [root, staging, restore].forEach(FolderSyncDisk.removeStaging) }
        let first = try FolderSyncDisk.publish([prepared("ALPHA", in: staging)], in: root)
        let good = try prepared("GOOD", in: staging)
        let broken = try prepared("BRAVO", in: staging)
        try Data("WRONG".utf8).write(to: broken.stagedURL)
        #expect(throws: (any Error).self) { try FolderSyncDisk.publish([good, broken], in: root) }
        let namespace = root.appendingPathComponent(FolderSyncDisk.namespace)
        let failed = try FolderSyncDisk.inventory(in: root)
        #expect(failed.snapshots == [first])
        #expect(failed.pendingCount == 0)
        #expect(failed.draftCount == 1)
        let paths = try FileManager.default.contentsOfDirectory(atPath: namespace.path)
        let failedDraft = try #require(paths.first(where: { $0.hasPrefix(FolderSyncDisk.draftPrefix) }))
        let failedURL = namespace.appendingPathComponent(failedDraft)
        #expect(FileManager.default.fileExists(atPath: failedURL.appendingPathComponent(FolderSyncDisk.assetName(good.book)).path))
        #expect(!FileManager.default.fileExists(atPath: failedURL.appendingPathComponent("manifest.json").path))
        let restored = try FolderSyncDisk.stage(first, from: root, into: restore)
        #expect(try Data(contentsOf: restored[0].stagedURL) == Data("ALPHA".utf8))

        // An incomplete foreign publication is never assumed abandoned or removed.
        let foreignID = UUID()
        let foreign = namespace.appendingPathComponent(FolderSyncDisk.draftPrefix + foreignID.uuidString)
        try FileManager.default.createDirectory(at: foreign, withIntermediateDirectories: false)
        let sentinel = foreign.appendingPathComponent("foreign.txt")
        try Data("untouched".utf8).write(to: sentinel)
        let third = try FolderSyncDisk.publish([prepared("CHARLIE", in: staging)], in: root)
        let recovered = try FolderSyncDisk.inventory(in: root)
        #expect(Set(recovered.snapshots.map(\.id)) == Set([first.id, third.id]))
        #expect(recovered.draftCount == 2)
        #expect(recovered.pendingCount == 0)
        #expect(try Data(contentsOf: sentinel) == Data("untouched".utf8))
        #expect(FileManager.default.fileExists(atPath: failedURL.path))
    }

    @Test("Local publication receipt remains pending until its exact ID is listed")
    func publicationReceipt() throws {
        let root = try directory(), staging = try directory()
        defer { [root, staging].forEach(FolderSyncDisk.removeStaging) }
        let before = try FolderSyncDisk.inventory(in: root)
        let manifest = try FolderSyncDisk.publish([prepared("ALPHA", in: staging)], in: root)
        var receipt = FolderSyncPublicationReceipt()
        receipt.record(manifest.id)
        // Failure or a stale listing cannot clear the receipt or make another write.
        receipt.observe(before)
        #expect(receipt.awaitingID == manifest.id)
        var reopened = FolderSyncPublicationReceipt(awaitingID: receipt.awaitingID)
        reopened.observe(try FolderSyncDisk.inventory(in: root))
        #expect(reopened.awaitingID == nil)
        #expect(try FolderSyncDisk.inventory(in: root).snapshots == [manifest])
    }
}
