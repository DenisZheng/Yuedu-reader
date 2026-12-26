import Foundation

protocol ReadingPositionStore: AnyObject, Sendable {
    func save(_ position: CoreTextReadingPosition, for bookId: String) async
    func load(for bookId: String) async -> CoreTextReadingPosition?
    func loadSync(for bookId: String) -> CoreTextReadingPosition?
    func savedChapter(for bookId: String) -> Int?
    func flush(for bookId: String) async
    /// Whether the saved position was written by a build whose browser engine gives every
    /// picture one character of a chapter's source text (YueduCoreText 0.11). A position
    /// written before is moved once by `PictureOffsetMigration`.
    func countsPictures(for bookId: String) -> Bool
}

extension ReadingPositionStore {
    func savedChapter(for bookId: String) -> Int? { loadSync(for: bookId)?.spineIndex }
    /// A store with no files from before 0.11 holds nothing to move.
    func countsPictures(for bookId: String) -> Bool { true }
}

final class JSONFileReadingPositionStore: ReadingPositionStore {
    // All instances target the same per-book files. Serialize the short write
    // critical section so a confirmed folder replacement cannot race reader saves.
    private static let positionWriteLock = NSLock()
    // Same-process active reader ownership, including a closing reader's queued save.
    // Keyed by the actual position path (not only UUID): fixture/device stores can
    // hold separate position folders. All accesses take the existing write lock.
    private nonisolated(unsafe) static var activeReaders: [String: Int] = [:]

    final class ReaderLease: Sendable {
        fileprivate let key: String
        // Accessed only under the same lock that publishes a position.
        fileprivate nonisolated(unsafe) var saveGeneration: UInt64 = 0
        fileprivate init(key: String) { self.key = key }

        func advanceSaveGeneration() -> UInt64 {
            JSONFileReadingPositionStore.positionWriteLock.withLock {
                saveGeneration &+= 1
                return saveGeneration
            }
        }

        var currentSaveGeneration: UInt64 {
            JSONFileReadingPositionStore.positionWriteLock.withLock { saveGeneration }
        }
        deinit { JSONFileReadingPositionStore.releaseReaderLease(key) }
    }

    private let baseURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(baseURL: URL = StorageLocations.readingPosition) {
        self.baseURL = baseURL
    }

    private func fileURL(for bookId: String) -> URL {
        baseURL.appendingPathComponent("\(bookId).json")
    }

    private func readerKey(for bookId: String) -> String {
        fileURL(for: bookId).standardizedFileURL.path
    }

    func retainReaderLease(for bookId: String) -> ReaderLease {
        let key = readerKey(for: bookId)
        Self.positionWriteLock.withLock {
            Self.activeReaders[key, default: 0] += 1
        }
        return ReaderLease(key: key)
    }

    private static func releaseReaderLease(_ key: String) {
        positionWriteLock.withLock {
            if let count = activeReaders[key], count > 1 { activeReaders[key] = count - 1 }
            else { activeReaders.removeValue(forKey: key) }
        }
    }

    func save(_ position: CoreTextReadingPosition, for bookId: String) async {
        await save(position, for: bookId, folderTXTProof: nil)
    }

    // The optional TXT witness is committed in the same atomic file as the actual
    // reader location. All other ordinary writers clear it and cannot forge a
    // relationship from whichever chapter map or settings happen to be current.
    func save(_ position: CoreTextReadingPosition, for bookId: String, folderTXTProof: FolderTXTPositionProof?,
              readerLease: ReaderLease? = nil, expectedGeneration: UInt64? = nil) async {
        // A converted book's text version, from its reader (`ConvertedTextVersions`).
        Self.positionWriteLock.withLock {
            // The save can leave MainActor before entering this write lock.
            // A retired renderer's witness must not publish even in that gap.
            if folderTXTProof != nil, expectedGeneration == nil { return }
            if let expectedGeneration {
                guard let readerLease, readerLease.key == readerKey(for: bookId),
                      readerLease.saveGeneration == expectedGeneration,
                      Self.activeReaders[readerLease.key, default: 0] > 0 else { return }
            }
            let textVersion = ConvertedTextVersions.shared.version(for: bookId)
            let item = ReadingPositionSyncItem(bookId: bookId, position: position,
                                               countsPictures: true, textVersion: textVersion)
            let proof = folderTXTProof.flatMap {
                $0.verifies(item, assetSHA256: $0.identity.assetSHA256) ? $0 : nil
            }
            guard let data = try? encoder.encode(StoredPosition(position, textVersion: textVersion, folderTXTProof: proof)) else { return }
            let url = fileURL(for: bookId)
            try? data.write(to: url, options: .atomic)
        }
        AppLogger.cache("[ProgressTrace][PositionStore] save bookId=\(bookId) spine=\(position.spineIndex) charOffset=\(position.charOffset)")
    }

    func load(for bookId: String) async -> CoreTextReadingPosition? {
        loadSync(for: bookId)
    }

    func loadSync(for bookId: String) -> CoreTextReadingPosition? {
        let url = fileURL(for: bookId)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            AppLogger.cache("[ProgressTrace][PositionStore] load bookId=\(bookId) result=miss")
            return nil
        }
        let position = try? decoder.decode(CoreTextReadingPosition.self, from: data)
        AppLogger.cache("[ProgressTrace][PositionStore] load bookId=\(bookId) spine=\(position?.spineIndex.description ?? "nil") charOffset=\(position?.charOffset.description ?? "nil")")
        if position != nil, ConvertedTextVersions.shared.version(for: bookId) != nil {
            let stamp = (try? decoder.decode(StoredPosition.self, from: data))?.textVersion
            guard ConvertedTextVersions.shared.indexesReadText(stamp, bookId: bookId) else {
                // Its offsets index another text. The reader's first save replaces it at this
                // device's version: last writer wins, as across devices.
                AppLogger.cache("[ConvertedText] position of another text version not restored bookId=\(bookId) stamp=\(stamp.map(String.init) ?? "none")", level: .notice)
                return nil
            }
        }
        return position
    }

    /// Only the chapter ordinal is needed for the unread count. Do not log
    /// ordinary absence or reinterpret a corrupt file as a verified position.
    func savedChapter(for bookId: String) -> Int? {
        do {
            let data = try Data(contentsOf: fileURL(for: bookId))
            return try JSONDecoder().decode(CoreTextReadingPosition.self, from: data).spineIndex
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        } catch {
            AppLogger.cache("Reading position unavailable for unread count", level: .error)
            return nil
        }
    }

    func flush(for bookId: String) async {
    }

    func countsPictures(for bookId: String) -> Bool {
        guard let data = try? Data(contentsOf: fileURL(for: bookId)) else { return true }
        do {
            return try decoder.decode(StoredPosition.self, from: data).countsPictures == true
        } catch {
            AppLogger.cache("[PictureOffsets] unreadable position file bookId=\(bookId): \(error)")
            return true
        }
    }

    /// The file: the position's own keys, which older builds decode, and the stamps they
    /// ignore — 0.11's, and a converted book's text version (`ConvertedTextVersions`). A
    /// position written through `replacePositionsFromSync` carries no 0.11 stamp: another
    /// device's build wrote it. It keeps the text version that device stamped.
    fileprivate struct StoredPosition: Codable {
        let spineIndex: Int
        let charOffset: Int
        var translationOffset: Int?
        var countsPictures: Bool?
        var textVersion: Int?
        var folderTXTProof: FolderTXTPositionProof?

        init(_ position: CoreTextReadingPosition, countsPictures: Bool? = true, textVersion: Int?,
             folderTXTProof: FolderTXTPositionProof? = nil) {
            spineIndex = position.spineIndex
            charOffset = position.charOffset
            translationOffset = position.translationOffset
            self.countsPictures = countsPictures
            self.textVersion = textVersion
            self.folderTXTProof = folderTXTProof
        }
    }

    /// Another device's positions, from Firestore. They carry no 0.11 stamp.
    static func replacePositionsFromSync(_ positions: [String: SyncedReadingPosition]) {
        JSONFileReadingPositionStore().applySyncItems(positions.map { bookId, synced in
            ReadingPositionSyncItem(bookId: bookId, position: synced.position, textVersion: synced.textVersion)
        })
    }

    // MARK: Sync

    /// Every book's saved position, with when it was saved: the file's modification date, the
    /// clock iCloud merges positions by (`ICloudSyncManager`, "reading_positions_v1"). Only
    /// `<book id>.json` files: the folder also holds TXT re-index journals.
    func syncItems() -> [(item: ReadingPositionSyncItem, savedAt: Date)] {
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: baseURL.path)
        } catch {
            AppLogger.cache("[PositionSync] position folder unreadable: \(error)", level: .error)
            return []
        }
        return names.compactMap { name -> (item: ReadingPositionSyncItem, savedAt: Date)? in
            guard name.hasSuffix(".json") else { return nil }
            let bookId = String(name.dropLast(".json".count))
            guard UUID(uuidString: bookId) != nil else { return nil }
            let url = baseURL.appendingPathComponent(name)
            do {
                let saved = try decoder.decode(StoredPosition.self, from: Data(contentsOf: url))
                let savedAt = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
                return (ReadingPositionSyncItem(bookId: bookId, saved), savedAt ?? .distantPast)
            } catch {
                AppLogger.cache("[PositionSync] unreadable position file bookId=\(bookId): \(error)", level: .error)
                return nil
            }
        }
    }

    /// Strict per-book read: absence is distinguished from failure/corruption.
    /// Folder snapshots must not infer deletion from syncItems() filtering an error.
    func folderSyncItem(bookID: UUID) throws -> ReadingPositionSyncItem? {
        try folderSyncRecord(bookID: bookID)?.item
    }

    func folderSyncRecord(bookID: UUID) throws -> FolderSyncPositionRecord? {
        try Self.positionWriteLock.withLock { try readFolderSyncRecord(bookID: bookID) }
    }

    private func readFolderSyncItem(bookID: UUID) throws -> ReadingPositionSyncItem? {
        try readFolderSyncRecord(bookID: bookID)?.item
    }

    private func readFolderSyncRecord(bookID: UUID) throws -> FolderSyncPositionRecord? {
        let url = fileURL(for: bookID.uuidString)
        let file: FileHandle
        do { file = try FileHandle(forReadingFrom: url) }
        catch let error as NSError where
            (error.domain == NSCocoaErrorDomain &&
             (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) ||
            (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue)) {
            return nil
        }
        defer { try? file.close() }
        guard let bytes = try file.read(upToCount: 8193), bytes.count <= 8192 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let saved = try JSONDecoder().decode(StoredPosition.self, from: bytes)
        let item = ReadingPositionSyncItem(bookId: bookID.uuidString, saved)
        guard item.spineIndex >= 0, item.charOffset >= 0,
              item.translationOffset.map({ $0 >= 0 }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return FolderSyncPositionRecord(item: item, txtProof: saved.folderTXTProof)
    }

    private func pendingTXTURL(for bookID: UUID) -> URL {
        baseURL.appendingPathComponent(bookID.uuidString + ".txt-folder-pending.json")
    }

    private func readPendingFolderTXTPosition(bookID: UUID) throws -> FolderTXTPendingPosition? {
        let file: FileHandle
        do { file = try FileHandle(forReadingFrom: pendingTXTURL(for: bookID)) }
        catch let error as NSError where
            (error.domain == NSCocoaErrorDomain &&
             (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError)) ||
            (error.domain == NSPOSIXErrorDomain && error.code == Int(POSIXErrorCode.ENOENT.rawValue)) {
            return nil
        }
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 8193), data.count <= 8192 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return try JSONDecoder().decode(FolderTXTPendingPosition.self, from: data)
    }

    func pendingFolderTXTPosition(bookID: UUID) throws -> FolderTXTPendingPosition? {
        try Self.positionWriteLock.withLock { try readPendingFolderTXTPosition(bookID: bookID) }
    }

    /// A fresh TXT may receive a candidate, but never a numeric position before
    /// its actual chapter map/renderer has verified the saved coordinate space.
    /// Existing positions are intentionally not replaced in this bounded path.
    func queueFolderTXTPosition(_ pending: FolderTXTPendingPosition, bookID: UUID) -> FolderSyncPositionReceipt {
        Self.positionWriteLock.withLock {
            guard pending.item.bookId == bookID.uuidString,
                  pending.proof.verifies(pending.item, assetSHA256: pending.proof.identity.assetSHA256) else {
                return .txtCoordinatesUnverified
            }
            guard Self.activeReaders[readerKey(for: bookID.uuidString)] == nil else { return .activeReader }
            do {
                guard try readFolderSyncItem(bookID: bookID) == nil else { return .conflict }
                if let previous = try readPendingFolderTXTPosition(bookID: bookID) {
                    return previous == pending ? .txtVerificationPending : .conflict
                }
                // Publish a complete proposal exclusively. An interrupted private
                // stage can never leave a partially visible pending record.
                let temp = baseURL.appendingPathComponent(".folder-sync-proposal-" + UUID().uuidString)
                try JSONEncoder().encode(pending).write(to: temp, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: temp) }
                try FileManager.default.linkItem(at: temp, to: pendingTXTURL(for: bookID))
                return try readPendingFolderTXTPosition(bookID: bookID) == pending ? .txtVerificationPending : .writeFailed
            } catch { return .writeFailed }
        }
    }

    /// Single reader owns the first-open verification. Compare the exact pending
    /// record and require that no ordinary save created a local position meanwhile.
    func commitVerifiedFolderTXTPosition(_ expected: FolderTXTPendingPosition, actualProof: FolderTXTPositionProof,
                                         bookID: UUID, readerLease: ReaderLease, expectedGeneration: UInt64) -> FolderSyncPositionReceipt {
        Self.positionWriteLock.withLock {
            guard expected.proof == actualProof,
                  actualProof.verifies(expected.item, assetSHA256: actualProof.identity.assetSHA256) else {
                return .txtCoordinatesUnverified
            }
            let key = readerKey(for: bookID.uuidString)
            guard readerLease.key == key, Self.activeReaders[key] == 1 else { return .activeReader }
            guard readerLease.saveGeneration == expectedGeneration else { return .conflict }
            do {
                guard try readPendingFolderTXTPosition(bookID: bookID) == expected,
                      try readFolderSyncItem(bookID: bookID) == nil else { return .conflict }
                let result = restoreFolderSyncItemWhileLocked(expected.item, bookID: bookID,
                    replaceExisting: false, allowSingleActiveReader: true, txtProof: actualProof)
                if result == .applied {
                    do { try FileManager.default.removeItem(at: pendingTXTURL(for: bookID)) }
                    catch { AppLogger.cache("[FolderSync] verified TXT proposal cleanup failed", level: .error) }
                }
                return result
            } catch { return .writeFailed }
        }
    }

    /// Distinct outcomes for folder restore; unknown or differing content/position
    /// is never silently reported as identical or overwritten by default.
    func restoreFolderSyncItem(_ item: ReadingPositionSyncItem, bookID: UUID,
                               replaceExisting: Bool = false) -> FolderSyncPositionReceipt {
        Self.positionWriteLock.withLock {
            restoreFolderSyncItemWhileLocked(item, bookID: bookID, replaceExisting: replaceExisting)
        }
    }

    private func restoreFolderSyncItemWhileLocked(_ item: ReadingPositionSyncItem, bookID: UUID,
                                                  replaceExisting: Bool,
                                                  allowSingleActiveReader: Bool = false,
                                                  txtProof: FolderTXTPositionProof? = nil) -> FolderSyncPositionReceipt {
        guard item.bookId == bookID.uuidString, item.spineIndex >= 0, item.charOffset >= 0,
              item.translationOffset.map({ $0 >= 0 }) ?? true else { return .writeFailed }
        // The admitted local formats are not converted publications.
        guard item.textVersion == nil, ConvertedTextVersions.shared.version(for: bookID.uuidString) == nil else {
            return .incompatibleVersion
        }
        // Do not race a live reader or a previously captured, delayed save. That
        // owner must finish before importing progress; otherwise a late save could
        // overwrite a successfully read-back restoration without further user input.
        let readerCount = Self.activeReaders[readerKey(for: bookID.uuidString)] ?? 0
        guard readerCount == (allowSingleActiveReader ? 1 : 0) else { return .activeReader }
        do {
            let current = try readFolderSyncItem(bookID: bookID)
            if let current {
                guard current.textVersion == item.textVersion else { return .incompatibleVersion }
                if current == item { return .alreadyMatching }
                guard replaceExisting else { return .conflict }
            }
            let stored = StoredPosition(item.position, countsPictures: item.countsPictures, textVersion: item.textVersion,
                                        folderTXTProof: txtProof)
            let data = try JSONEncoder().encode(stored)
            let url = fileURL(for: bookID.uuidString)
            if current == nil {
                // A new reader may create this file before the restore arrives.
                // Exclusive publication from our private stage preserves that write.
                let temp = baseURL.appendingPathComponent(".folder-sync-" + UUID().uuidString)
                try data.write(to: temp, options: .withoutOverwriting)
                defer { try? FileManager.default.removeItem(at: temp) }
                do { try FileManager.default.linkItem(at: temp, to: url) }
                catch {
                    if let appeared = try readFolderSyncItem(bookID: bookID) {
                        return appeared == item ? .alreadyMatching : .conflict
                    }
                    throw error
                }
            } else {
                // Only the caller's explicit conflict-resolution choice may replace
                // an existing position, and never across incompatible versions.
                guard try readFolderSyncItem(bookID: bookID) == current else { return .conflict }
                try data.write(to: url, options: .atomic)
            }
            return try readFolderSyncRecord(bookID: bookID) == FolderSyncPositionRecord(item: item, txtProof: txtProof)
                ? .applied : .writeFailed
        } catch {
            return .writeFailed
        }
    }

    /// Writes the positions another device saved over this device's, as that device stamped
    /// them, and returns how many it wrote. One already saved here as it is, or one of a text
    /// version other than this device's saved position, is left: each version indexes its own
    /// text, and this device can read only its own.
    @discardableResult
    func applySyncItems(_ items: [ReadingPositionSyncItem]) -> Int {
        Self.positionWriteLock.withLock { applySyncItemsWhileLocked(items) }
    }

    private func applySyncItemsWhileLocked(_ items: [ReadingPositionSyncItem]) -> Int {
        var written = 0
        for item in items {
            let url = fileURL(for: item.bookId)
            if FileManager.default.fileExists(atPath: url.path) {
                do {
                    let saved = try decoder.decode(StoredPosition.self, from: Data(contentsOf: url))
                    if ReadingPositionSyncItem(bookId: item.bookId, saved) == item { continue }
                    if (saved.textVersion ?? ConvertedTextVersions.unstamped) != (item.textVersion ?? ConvertedTextVersions.unstamped) {
                        AppLogger.cache("[ConvertedText] synced position of another text version kept apart bookId=\(item.bookId) saved=\(saved.textVersion.map(String.init) ?? "none") synced=\(item.textVersion.map(String.init) ?? "none")", level: .notice)
                        continue
                    }
                } catch {
                    AppLogger.cache("[PositionSync] unreadable position file bookId=\(item.bookId), replaced: \(error)", level: .error)
                }
            }
            let stored = StoredPosition(item.position, countsPictures: item.countsPictures, textVersion: item.textVersion)
            do {
                try encoder.encode(stored).write(to: url, options: .atomic)
                written += 1
                AppLogger.cache("[ProgressTrace][PositionStore] synced bookId=\(item.bookId) spine=\(item.spineIndex) charOffset=\(item.charOffset)")
            } catch {
                AppLogger.cache("[PositionSync] synced position not written bookId=\(item.bookId): \(error)", level: .error)
            }
        }
        return written
    }
}

/// One book's saved text-reader position as iCloud syncs it: what its file holds, the stamps
/// included, so the device it reaches reads it as the device that saved it did. Text readers
/// restore only from this file (`ReaderNavigator.restore()`); the book record's
/// `currentPosition` is the shelf's percentage, and does not place the reader.
struct ReadingPositionSyncItem: Codable, Equatable, Sendable {
    var bookId: String
    var spineIndex: Int
    var charOffset: Int
    var translationOffset: Int?
    /// The file's 0.11 stamp (`PictureOffsetMigration`); absent from one saved unstamped,
    /// which the receiving device moves once, as the saving device would have.
    var countsPictures: Bool?
    /// A converted book's text version (`ConvertedTextVersions`).
    var textVersion: Int?

    init(bookId: String, position: CoreTextReadingPosition, countsPictures: Bool? = nil, textVersion: Int? = nil) {
        self.bookId = bookId
        spineIndex = position.spineIndex
        charOffset = position.charOffset
        translationOffset = position.translationOffset
        self.countsPictures = countsPictures
        self.textVersion = textVersion
    }

    fileprivate init(bookId: String, _ saved: JSONFileReadingPositionStore.StoredPosition) {
        self.init(bookId: bookId,
                  position: CoreTextReadingPosition(spineIndex: saved.spineIndex, charOffset: saved.charOffset,
                                                    translationOffset: saved.translationOffset),
                  countsPictures: saved.countsPictures, textVersion: saved.textVersion)
    }

    var position: CoreTextReadingPosition {
        CoreTextReadingPosition(spineIndex: spineIndex, charOffset: charOffset, translationOffset: translationOffset)
    }
}

/// A reading position from another device, with the converted text version it indexes
/// (nil for a book that is not converted, or one saved unstamped).
struct SyncedReadingPosition: Equatable, Sendable {
    var position: CoreTextReadingPosition
    var textVersion: Int? = nil
}
