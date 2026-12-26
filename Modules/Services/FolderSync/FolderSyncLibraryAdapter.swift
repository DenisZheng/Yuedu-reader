import CryptoKit
import Darwin
import Foundation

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
}

struct FolderSyncPreparedBook: Sendable {
    let book: FolderSyncBook
    let stagedURL: URL
}

enum FolderSyncContentReceipt: String, Sendable, Equatable {
    case imported, alreadyMatching, conflict
}

enum FolderSyncPositionReceipt: String, Sendable, Equatable {
    case none, applied, alreadyMatching, conflict, incompatibleVersion, txtCoordinatesUnverified, activeReader, writeFailed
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

    static func supports(_ book: ReadingBook) -> Bool {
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
        let position = try positionStore.folderSyncItem(bookID: bookID)
        let staged = stagingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: false)
        let identity = try await copyAndHash(source: source, destination: staged)
        do {
            guard let current = store.shelfRecord(id: bookID), supports(current),
                  current.contentFilename == filename,
                  current.title == local.title, current.author == local.author,
                  try positionStore.folderSyncItem(bookID: bookID) == position else {
                throw FolderSyncLibraryError.changedLibrary
            }
            let book = FolderSyncBook(id: bookID, title: local.title, author: local.author,
                                      suffix: suffix, assetSHA256: identity.sha256,
                                      byteCount: identity.byteCount, position: position)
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
                        replacePosition: Bool = false,
                        documentsDirectory: URL = StorageLocations.documents,
                        positionStore: JSONFileReadingPositionStore = .init()) async throws -> FolderSyncRestoreResult {
        try validate(book)
        let expected = AssetIdentity(sha256: book.assetSHA256, byteCount: book.byteCount)
        guard try await copyAndHash(source: stagedURL, destination: nil) == expected else {
            throw FolderSyncLibraryError.checksumMismatch
        }

        if let existing = store.readingRecord(id: book.id) {
            guard supports(existing),
                  (existing.contentFilename as NSString).pathExtension.lowercased() == book.suffix else {
                return .init(content: .conflict, position: .none)
            }
            let source = documentsDirectory.appendingPathComponent(existing.contentFilename, isDirectory: false)
            let localIdentity = try await copyAndHash(source: source, destination: nil)
            guard localIdentity == expected,
                  store.shelfRecord(id: book.id)?.contentFilename == existing.contentFilename else {
                return .init(content: .conflict, position: .none)
            }
            try await store.verifyFolderSyncBookPersisted(id: book.id, filename: existing.contentFilename)
            guard try await copyAndHash(source: source, destination: nil) == expected,
                  store.shelfRecord(id: book.id)?.contentFilename == existing.contentFilename else {
                return .init(content: .conflict, position: .none)
            }
            return .init(content: .alreadyMatching,
                         position: restorePosition(book, store: positionStore, replacePosition: replacePosition))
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
        guard !store.recordIDs.contains(book.id) else {
            // The generated file is deliberately retained; no user content is removed.
            throw FolderSyncLibraryError.changedLibrary
        }
        var imported = ReadingBook(id: book.id, title: book.title, author: book.author,
                                   source: book.suffix == "epub" ? "local_epub" : "local",
                                   contentFilename: filename)
        imported.contentPipelineKind = book.suffix == "epub" ? .epub : .txt
        try await store.insertFolderSyncBook(imported)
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
        // TXT numeric positions index a *particular* published chapter map. Matching
        // source bytes, UUID, or even today's rule set cannot prove which map was
        // used when this unstamped V1 position was saved. A freshly imported TXT
        // with a position but no corresponding cached index cannot open at all.
        // Keep the snapshot's legacy position intact, but never create or replace
        // the destination TXT position file until we can verify its source identity.
        guard book.suffix != "txt" else { return .txtCoordinatesUnverified }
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
