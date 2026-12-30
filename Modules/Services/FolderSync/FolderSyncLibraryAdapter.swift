import CryptoKit
import Darwin
import Foundation

/// Evidence from one actual, published TXT index and one settled rendered chapter.
/// Numeric positions are accepted only within this matching coordinate space. This
/// is intentionally not a promise to remap changed chapter rules or transformations.
struct FolderTXTIndexIdentity: Codable, Equatable, Sendable {
    let version: Int
    let parserVersion: Int
    let assetSHA256: String
    let indexSHA256: String
    let encoding: UInt
    let chapterCount: Int
}

struct FolderTXTPositionProof: Codable, Equatable, Sendable {
    let identity: FolderTXTIndexIdentity
    let spineIndex: Int
    let charOffset: Int
    let renderedSHA256: String
    let renderedUTF16Length: Int

    func verifies(_ item: ReadingPositionSyncItem, assetSHA256: String) -> Bool {
        identity.version == 1 && identity.parserVersion == TXTChapterParser.indexVersion &&
        identity.assetSHA256 == assetSHA256 && Self.validDigest(identity.assetSHA256) &&
        Self.validDigest(identity.indexSHA256) && Self.validDigest(renderedSHA256) &&
        (1...16_384).contains(identity.chapterCount) &&
        (1...2_097_152).contains(renderedUTF16Length) &&
        spineIndex >= 0 && spineIndex < identity.chapterCount &&
        charOffset >= 0 && charOffset < renderedUTF16Length &&
        item.spineIndex == spineIndex && item.charOffset == charOffset &&
        item.translationOffset == nil && item.textVersion == nil && item.countsPictures == true
    }

    private static func validDigest(_ digest: String) -> Bool {
        digest.utf8.count == 64 &&
            digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// One live, canonical builder's source and index. Full-file hashing happens
/// lazily off the UI executor, once per reader/index generation. An externally
/// changed file can only export a stamp when the staged full SHA still matches;
/// the receiver independently verifies the actual rendered chapter text.
actor FolderTXTIndexWitness {
    private let file: TXTMappedTextFile
    private let indexes: [TXTMappedChapterIndex]
    private var cachedIdentity: FolderTXTIndexIdentity?

    init(file: TXTMappedTextFile, indexes: [TXTMappedChapterIndex]) {
        self.file = file
        self.indexes = indexes
    }

    // Avoid charging ordinary reader saves an unbounded additional full-file
    // scan. Large TXT snapshots still preserve their bytes and legacy position.
    static let maximumWitnessBytes = 64 * 1024 * 1024

    func identity() throws -> FolderTXTIndexIdentity? {
        guard file.byteCount > 0, file.byteCount <= Self.maximumWitnessBytes,
              (1...16_384).contains(indexes.count) else { return nil }
        try Task.checkCancellation()
        if let cachedIdentity { return cachedIdentity }
        let identity = try SourcePerfTrace.span("folderSync.txt.proof",
            "bytes=\(file.byteCount) chapters=\(indexes.count) main=\(Thread.isMainThread)") {
            var previousEnd = 0
            for (ordinal, entry) in indexes.enumerated() {
                guard entry.index == ordinal, entry.byteRange.lowerBound >= previousEnd,
                      entry.byteRange.upperBound <= file.byteCount else {
                    throw TXTLocationMigration.Failure.invalidIndex
                }
                previousEnd = entry.byteRange.upperBound
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let encodedIndex = try encoder.encode(indexes)
            return FolderTXTIndexIdentity(version: 1, parserVersion: TXTChapterParser.indexVersion,
                assetSHA256: Self.hash(file.data), indexSHA256: Self.hash(encodedIndex),
                encoding: file.encoding.rawValue, chapterCount: indexes.count)
        }
        try Task.checkCancellation()
        cachedIdentity = identity
        return identity
    }

    func proof(position: CoreTextReadingPosition, renderedText: String) throws -> FolderTXTPositionProof? {
        guard indexes.indices.contains(position.spineIndex), position.translationOffset == nil,
              position.charOffset >= 0, renderedText.utf8.count <= 2_097_152 else { return nil }
        let length = renderedText.utf16.count
        guard position.charOffset < length, let identity = try identity() else { return nil }
        try Task.checkCancellation()
        return FolderTXTPositionProof(identity: identity, spineIndex: position.spineIndex,
            charOffset: position.charOffset, renderedSHA256: Self.hash(Data(renderedText.utf8)),
            renderedUTF16Length: length)
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Captured from the actual settled chapter, not regenerated from current global rules.
struct FolderTXTSaveEvidence: Sendable {
    let witness: FolderTXTIndexWitness
    let renderedText: String

    func proof(for position: CoreTextReadingPosition) async -> FolderTXTPositionProof? {
        do { return try await witness.proof(position: position, renderedText: renderedText) }
        catch {
            // A missing proof is intentional: still save the ordinary position,
            // but it cannot be considered a portable TXT reading location.
            return nil
        }
    }
}

struct FolderSyncPositionRecord: Equatable, Sendable {
    let item: ReadingPositionSyncItem
    let txtProof: FolderTXTPositionProof?
}

struct FolderTXTPendingPosition: Codable, Equatable, Sendable {
    let item: ReadingPositionSyncItem
    let proof: FolderTXTPositionProof
}

/// Independent, minimal, portable local-library schema. Do not encode ReadingBook
/// itself: online-source settings, browsing runtime state and URLs are not admitted.
struct FolderSyncBook: Codable, Equatable, Sendable {
    var id: UUID
    var title: String
    var author: String
    var suffix: String
    var assetSHA256: String
    var byteCount: Int
    var position: ReadingPositionSyncItem?
    var txtProof: FolderTXTPositionProof? = nil
}

struct FolderSyncPreparedBook: Sendable {
    let book: FolderSyncBook
    let stagedURL: URL
}

enum FolderSyncContentReceipt: String, Sendable, Equatable {
    case imported, alreadyMatching, conflict
}

enum FolderSyncPositionReceipt: String, Sendable, Equatable {
    case none, applied, alreadyMatching, conflict, incompatibleVersion, txtCoordinatesUnverified, txtVerificationPending, activeReader, writeFailed
}

struct FolderSyncRestoreResult: Sendable, Equatable {
    let content: FolderSyncContentReceipt
    let position: FolderSyncPositionReceipt
}

enum FolderSyncLibraryError: LocalizedError {
    case unsupportedBook, invalidManifest, invalidFile, tooLarge, changedLibrary, checksumMismatch, metadataNotSaved

    var errorDescription: String? {
        switch self {
        case .unsupportedBook: "Unsupported local book"
        case .invalidManifest: "Invalid book metadata"
        case .invalidFile: "Book is missing or is not a regular file"
        case .tooLarge: "Book exceeds the folder sync size limit"
        case .changedLibrary: "Library changed during the folder operation; please try again"
        case .checksumMismatch: "Book content checksum mismatch"
        case .metadataNotSaved: "The local library could not durably save the book metadata"
        }
    }
}

@MainActor
enum FolderSyncLibraryAdapter {
    nonisolated static let maximumBookBytes = 512 * 1024 * 1024

    nonisolated static func supports(_ book: ReadingBook) -> Bool {
        guard book.isInBookshelf, !book.isOnline, book.remoteSource == nil,
              book.module == nil, book.bookSourceId == nil, book.bookInfoURL == nil, book.tocURL == nil,
              book.aozora == nil, book.mobi == nil, !book.isLegacyParsedEPUB,
              safeBasename(book.contentFilename) else { return false }
        let suffix = (book.contentFilename as NSString).pathExtension.lowercased()
        switch suffix {
        case "txt": return book.source == "local" && book.resolvedPipelineKind == .txt
        case "epub": return book.source == "local_epub" && book.resolvedPipelineKind == .epub
        default: return false
        }
    }

    nonisolated static func isLocalEPUB(_ book: ReadingBook) -> Bool {
        book.source == "local_epub" && supports(book)
    }

    // 预览只决定是否提示，执行时仍按当前书架和真实文件重新校验。
    @concurrent
    nonisolated static func unverifiedMissingEPUBs(_ items: [FolderSyncBook], records: [ReadingBook],
                                                    documentsDirectory: URL = StorageLocations.documents) async -> [UUID: String] {
        SourcePerfTrace.span("folderSync.preview.missingEPUBs",
                             "main=\(Thread.isMainThread) books=\(records.count) items=\(items.count)", thresholdMs: 0) {
            let ids = Set(items.lazy.filter { $0.suffix == "epub" }.map(\.id))
            var missing = [UUID: String]()
            for book in records where ids.contains(book.id) && book.epubAssetSHA256 == nil && isLocalEPUB(book) {
                let url = documentsDirectory.appendingPathComponent(book.contentFilename)
                if !FileManager.default.fileExists(atPath: url.path) {
                    missing[book.id] = book.contentFilename
                }
            }
            return missing
        }
    }

    // 只有路径不存在才允许补书。权限错误、断开的符号链接和非普通文件都不能冒充缺失。
    @concurrent
    nonisolated static func epubDigestIfPresent(_ url: URL) async throws -> String? {
        var info = Darwin.stat()
        if url.path.withCString({ Darwin.lstat($0, &info) }) != 0 {
            guard errno == ENOENT else { throw FolderSyncLibraryError.invalidFile }
            return nil
        }
        guard (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw FolderSyncLibraryError.invalidFile }
        return try await copyAndHash(source: url, destination: nil).sha256
    }

    nonisolated static func safeBasename(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    nonisolated static func validate(_ book: FolderSyncBook) throws {
        guard ["txt", "epub"].contains(book.suffix),
              book.byteCount > 0, book.byteCount <= maximumBookBytes,
              book.assetSHA256.utf8.count == 64,
              book.assetSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              book.title.utf8.count <= 4096, book.author.utf8.count <= 4096 else {
            throw FolderSyncLibraryError.invalidManifest
        }
        if let position = book.position {
            guard position.bookId == book.id.uuidString,
                  position.spineIndex >= 0, position.charOffset >= 0,
                  position.translationOffset.map({ $0 >= 0 }) ?? true else {
                throw FolderSyncLibraryError.invalidManifest
            }
        }
    }

    /// The staged file is app-owned and the digest is computed over the *same*
    /// bytes written here. Caller owns stagingDirectory and its lifetime.
    static func prepareExport(bookID: UUID, store: BookStore, stagingDirectory: URL,
                              documentsDirectory: URL = StorageLocations.documents,
                              positionStore: JSONFileReadingPositionStore = .init()) async throws -> FolderSyncPreparedBook {
        guard let local = store.shelfRecord(id: bookID), supports(local) else {
            throw FolderSyncLibraryError.unsupportedBook
        }
        let filename = local.contentFilename
        let source = documentsDirectory.appendingPathComponent(filename, isDirectory: false)
        let suffix = (filename as NSString).pathExtension.lowercased()
        let record = try positionStore.folderSyncRecord(bookID: bookID)
        let staged = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        let identity = try await copyAndHash(source: source, destination: staged)
        do {
            if suffix == "epub", let known = local.epubAssetSHA256, known != identity.sha256 {
                throw FolderSyncLibraryError.checksumMismatch
            }
            guard let current = store.shelfRecord(id: bookID), supports(current),
                  current.epubAssetSHA256 == local.epubAssetSHA256,
                  current.contentFilename == filename,
                  current.title == local.title, current.author == local.author,
                  try positionStore.folderSyncRecord(bookID: bookID) == record else {
                throw FolderSyncLibraryError.changedLibrary
            }
            let proof = record.flatMap { record -> FolderTXTPositionProof? in
                guard suffix == "txt", let proof = record.txtProof,
                      proof.verifies(record.item, assetSHA256: identity.sha256) else { return nil }
                return proof
            }
            let book = FolderSyncBook(id: bookID, title: local.title, author: local.author,
                                      suffix: suffix, assetSHA256: identity.sha256,
                                      byteCount: identity.byteCount, position: record?.item, txtProof: proof)
            try validate(book)
            return FolderSyncPreparedBook(book: book, stagedURL: staged)
        } catch {
            // Only our generated staging file, never the original or a user file.
            try? FileManager.default.removeItem(at: staged)
            throw error
        }
    }

    /// stagedURL comes from transport's already-verified, app-owned restore stage.
    /// Re-check it here at the boundary. Existing local bytes and positions never
    /// get replaced unless explicitly requesting the remote compatible position.
    static func restore(_ book: FolderSyncBook, stagedURL: URL, store: BookStore,
                        replacePosition: Bool = false, confirmedLegacyFilename: String? = nil,
                        documentsDirectory: URL = StorageLocations.documents,
                        positionStore: JSONFileReadingPositionStore = .init()) async throws -> FolderSyncRestoreResult {
        try validate(book)
        let expected = AssetIdentity(sha256: book.assetSHA256, byteCount: book.byteCount)
        guard try await copyAndHash(source: stagedURL, destination: nil) == expected else {
            throw FolderSyncLibraryError.checksumMismatch
        }

        var missing: (url: URL, revision: UInt64)?
        if let existing = store.readingRecord(id: book.id) {
            let revision = store.mutationRevision
            guard supports(existing),
                  (existing.contentFilename as NSString).pathExtension.lowercased() == book.suffix,
                  book.suffix != "epub" || existing.epubAssetSHA256 == nil || existing.epubAssetSHA256 == book.assetSHA256 else {
                return .init(content: .conflict, position: .none)
            }
            let source = documentsDirectory.appendingPathComponent(existing.contentFilename, isDirectory: false)
            let digest: String?
            if book.suffix == "epub" {
                digest = try await epubDigestIfPresent(source)
            } else {
                digest = try await copyAndHash(source: source, destination: nil).sha256
            }
            guard store.mutationRevision == revision else { throw FolderSyncLibraryError.changedLibrary }
            if let digest {
                guard digest == expected.sha256 else { return .init(content: .conflict, position: .none) }
                try await store.verifyFolderSyncBookPersisted(id: book.id, filename: existing.contentFilename)
                guard try await copyAndHash(source: source, destination: nil) == expected,
                      store.mutationRevision == revision else {
                    return .init(content: .conflict, position: .none)
                }
                return .init(content: .alreadyMatching,
                             position: restorePosition(book, store: positionStore, replacePosition: replacePosition))
            }
            guard existing.epubAssetSHA256 != nil || confirmedLegacyFilename == existing.contentFilename else {
                return .init(content: .conflict, position: .none)
            }
            missing = (source, revision)
        }

        // Generated basename is never assembled from cloud path or title. The
        // copy engine uses exclusive creation and cannot overwrite another file.
        let filename = UUID().uuidString + "." + book.suffix
        let destination = documentsDirectory.appendingPathComponent(filename, isDirectory: false)
        guard try await copyAndHash(source: stagedURL, destination: destination) == expected else {
            // A corrupt or changed stage is not allowed to enter the shelf.
            try? FileManager.default.removeItem(at: destination)
            throw FolderSyncLibraryError.checksumMismatch
        }
        // Reuse the local import validation rules, without allocating a second book ID.
        do {
            try await validateRestoredContent(destination, book: book)
        } catch {
            do { try FileManager.default.removeItem(at: destination) }
            catch { AppLogger.cache("[FolderSync] invalid staged book cleanup failed", level: .error) }
            throw error
        }
        // Identity may have arrived on this device while bytes were being copied.
        if let missing {
            guard try await epubDigestIfPresent(missing.url) == nil,
                  store.mutationRevision == missing.revision else { throw FolderSyncLibraryError.changedLibrary }
        } else if store.recordIDs.contains(book.id) {
            // The generated file is deliberately retained; no user content is removed.
            throw FolderSyncLibraryError.changedLibrary
        }
        var imported = ReadingBook(id: book.id, title: book.title, author: book.author,
                                   source: book.suffix == "epub" ? "local_epub" : "local",
                                   contentFilename: filename)
        imported.contentPipelineKind = book.suffix == "epub" ? .epub : .txt
        if book.suffix == "epub" { imported.epubAssetSHA256 = book.assetSHA256 }
        try Task.checkCancellation()
        try await store.insertFolderSyncBook(imported, replacingMissingAt: missing?.revision)
        guard try await copyAndHash(source: destination, destination: nil) == expected,
              store.shelfRecord(id: book.id)?.contentFilename == filename else {
            return .init(content: .conflict, position: .none)
        }
        return .init(content: .imported,
                     position: restorePosition(book, store: positionStore, replacePosition: replacePosition))
    }

    @concurrent
    nonisolated private static func validateRestoredContent(_ url: URL, book: FolderSyncBook) async throws {
        if book.suffix == "epub" {
            let session = try await PublicationSession.open(sourceURL: url)
            guard session.layoutMode != .prePaginated else { throw FolderSyncLibraryError.unsupportedBook }
        } else {
            _ = try TXTMetadataProbe.probe(url: url, fallbackTitle: book.title)
        }
        try FileManager.default.setAttributes([.protectionKey: BookFileProtection.required], ofItemAtPath: url.path)
    }

    private static func restorePosition(_ book: FolderSyncBook, store: JSONFileReadingPositionStore,
                                        replacePosition: Bool) -> FolderSyncPositionReceipt {
        guard let item = book.position else { return .none }
        if book.suffix == "txt" {
            // Do not write numeric TXT progress during folder import: a fresh
            // reader has no chapter index yet. Store a proof-backed proposal only,
            // which the real first-open renderer verifies after publishing its index.
            guard let proof = book.txtProof, proof.verifies(item, assetSHA256: book.assetSHA256) else {
                return .txtCoordinatesUnverified
            }
            return store.queueFolderTXTPosition(.init(item: item, proof: proof), bookID: book.id)
        }
        return store.restoreFolderSyncItem(item, bookID: book.id, replaceExisting: replacePosition)
    }

    private struct AssetIdentity: Equatable, Sendable {
        let sha256: String
        let byteCount: Int
    }

    @concurrent
    nonisolated private static func copyAndHash(source: URL, destination: URL?) async throws -> AssetIdentity {
        guard source.isFileURL,
              try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw FolderSyncLibraryError.invalidFile
        }
        var coordinationError: NSError?
        var result: Result<AssetIdentity, Error>?
        NSFileCoordinator().coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result {
                let attributes = try readable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true, let size = attributes.fileSize,
                      size > 0 else { throw FolderSyncLibraryError.invalidFile }
                guard size <= maximumBookBytes else { throw FolderSyncLibraryError.tooLarge }
                // Do not allow a last-component symlink or a FIFO swapped in
                // after the resource-value check. Nonblocking is inert on files.
                let fd = readable.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
                guard fd >= 0 else { throw FolderSyncLibraryError.invalidFile }
                let input = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                defer { try? input.close() }
                var stat = Darwin.stat()
                guard fstat(fd, &stat) == 0,
                      (stat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG),
                      stat.st_size == size else { throw FolderSyncLibraryError.invalidFile }
                var output: FileHandle?
                var created = false
                do {
                    if let destination {
                        try Data().write(to: destination, options: .withoutOverwriting)
                        created = true
                        output = try FileHandle(forWritingTo: destination)
                    }
                    var hash = SHA256()
                    var count = 0
                    while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                        try Task.checkCancellation()
                        count += chunk.count
                        guard count <= maximumBookBytes else { throw FolderSyncLibraryError.tooLarge }
                        hash.update(data: chunk)
                        try output?.write(contentsOf: chunk)
                    }
                    guard count == size else { throw FolderSyncLibraryError.invalidFile }
                    try output?.synchronize()
                    try output?.close()
                    return AssetIdentity(sha256: hash.finalize().map { String(format: "%02x", $0) }.joined(),
                                         byteCount: count)
                } catch {
                    try? output?.close()
                    if created, let destination { try? FileManager.default.removeItem(at: destination) }
                    throw error
                }
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw FolderSyncLibraryError.invalidFile }
        return try result.get()
    }
}
