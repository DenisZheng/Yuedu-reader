import Foundation
import Darwin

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
    // 迁移开始时读取的位置必须仍是当前记录，否则保留后来写入的进度。
    func replacePosition(_ expected: CoreTextReadingPosition?, with position: CoreTextReadingPosition,
                         for bookId: String, requiresUncountedPictures: Bool = false) async -> Bool {
        guard !Task.isCancelled else { return false }
        if let files = self as? JSONFileReadingPositionStore {
            return await files.save(position, for: bookId, folderTXTProof: nil,
                                    condition: .matching(expected, requiresUncountedPictures: requiresUncountedPictures)) == .saved
        }
        guard loadSync(for: bookId) == expected,
              !requiresUncountedPictures || !countsPictures(for: bookId) else { return false }
        await save(position, for: bookId)
        return loadSync(for: bookId) == position
    }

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
    private struct ActiveReaders {
        var count = 0
        var latestWriter: UUID?
        var lastPublished: StoredPosition?
    }
    private nonisolated(unsafe) static var activeReaders: [String: ActiveReaders] = [:]

    enum SaveResult: Equatable, Sendable {
        case saved, conflict, failed, cancelled
    }

    enum WriteCondition: Sendable {
        case unconditional
        // nil 代表读到的位置文件不存在，不能和“无需核对”混为一谈。
        case matching(CoreTextReadingPosition?, requiresUncountedPictures: Bool)
    }

    final class ReaderLease: Sendable {
        fileprivate let key: String
        fileprivate let id = UUID()
        // Accessed only under the same lock that publishes a position.
        fileprivate nonisolated(unsafe) var saveGeneration: UInt64 = 0
        fileprivate let textVersion: Int?
        fileprivate init(key: String, textVersion: Int?) {
            self.key = key
            self.textVersion = textVersion
        }

        func advanceSaveGeneration(claimWrite: Bool = true) -> UInt64 {
            JSONFileReadingPositionStore.positionWriteLock.withLock {
                // 只有实际移动能取得写入权，退出时不能抢回另一个窗口已经更新的位置。
                if claimWrite { JSONFileReadingPositionStore.activeReaders[key]?.latestWriter = id }
                saveGeneration &+= 1
                return saveGeneration
            }
        }

        var currentSaveGeneration: UInt64 {
            JSONFileReadingPositionStore.positionWriteLock.withLock { saveGeneration }
        }

        var isCurrentWriter: Bool {
            JSONFileReadingPositionStore.positionWriteLock.withLock {
                JSONFileReadingPositionStore.activeReaders[key]?.latestWriter == id
            }
        }
        deinit { JSONFileReadingPositionStore.releaseReaderLease(key) }
    }

    private let baseURL: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(baseURL: URL = StorageLocations.readingPosition) {
        self.baseURL = baseURL
    }

    // 原子替换会更换位置文件的 inode，因此锁住独立的固定文件。进程退出时内核自动解锁。
    private func withPositionWrite<T>(for bookID: String, failure: T, _ body: () throws -> T) rethrows -> T {
        guard !bookID.isEmpty, !bookID.contains("/"), !bookID.utf8.contains(0) else { return failure }
        return try Self.positionWriteLock.withLock {
            let lock = baseURL.appendingPathComponent(".\(bookID).position.lock")
            let fd = open(lock.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else {
                AppLogger.cache("[PositionStore] 无法取得写锁，保留原位置", level: .error)
                return failure
            }
            defer { close(fd) }
            return try body()
        }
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
            Self.activeReaders[key, default: ActiveReaders()].count += 1
        }
        return ReaderLease(key: key, textVersion: ConvertedTextVersions.shared.version(for: bookId))
    }

    private static func releaseReaderLease(_ key: String) {
        positionWriteLock.withLock {
            if let count = activeReaders[key]?.count, count > 1 { activeReaders[key]?.count = count - 1 }
            else { activeReaders.removeValue(forKey: key) }
        }
    }

    func save(_ position: CoreTextReadingPosition, for bookId: String) async {
        await save(position, for: bookId, folderTXTProof: nil)
    }

    // The optional TXT witness is committed in the same atomic file as the actual
    // reader location. All other ordinary writers clear it and cannot forge a
    // relationship from whichever chapter map or settings happen to be current.
    @discardableResult
    func save(_ position: CoreTextReadingPosition, for bookId: String, folderTXTProof: FolderTXTPositionProof?,
              readerLease: ReaderLease? = nil, expectedGeneration: UInt64? = nil,
              condition: WriteCondition = .unconditional) async -> SaveResult {
        do {
            return try withPositionWrite(for: bookId, failure: SaveResult.failed) {
                guard !Task.isCancelled else { return .cancelled }
                let key = readerKey(for: bookId)
                if let readerLease {
                    guard readerLease.key == key, readerLease.saveGeneration == expectedGeneration,
                          Self.activeReaders[key]?.latestWriter == readerLease.id else { return .conflict }
                } else if folderTXTProof != nil || expectedGeneration != nil {
                    return .conflict
                }
                // 读失败不能被当作首次保存，否则退出阅读会抹掉仍可恢复的原记录。
                let current = try readStoredPosition(for: bookId)
                let textVersion = ConvertedTextVersions.shared.version(for: bookId)
                if let current, !ConvertedTextVersions.shared.indexesReadText(current.textVersion, bookId: bookId) {
                    Self.activeReaders[key]?.latestWriter = nil
                    return .conflict
                }
                if case let .matching(expected, requiresUncountedPictures) = condition {
                    let observed = current.map { ReadingPositionSyncItem(bookId: bookId, $0).position }
                    guard observed == expected, !requiresUncountedPictures || current?.countsPictures != true
                    else { return .conflict }
                }
                // 旧窗口不能把旧坐标盖上新正文的版本号，也不能覆盖独立写入者已替换的位置。
                if let readerLease,
                   readerLease.textVersion != textVersion || current != Self.activeReaders[key]?.lastPublished {
                    Self.activeReaders[key]?.latestWriter = nil
                    return .conflict
                }
                let item = ReadingPositionSyncItem(bookId: bookId, position: position,
                                                   countsPictures: true, textVersion: textVersion)
                try validate(item)
                let proof = folderTXTProof.flatMap {
                    $0.verifies(item, assetSHA256: $0.identity.assetSHA256) ? $0 : nil
                }
                let stored = StoredPosition(position, textVersion: textVersion, folderTXTProof: proof)
                let bytes = try encoder.encode(stored)
                guard !Task.isCancelled else { return .cancelled }
                try bytes.write(to: fileURL(for: bookId), options: .atomic)
                Self.activeReaders[key]?.lastPublished = stored
                if readerLease == nil { Self.activeReaders[key]?.latestWriter = nil }
                return .saved
            }
        } catch {
            AppLogger.cache("[PositionStore] 保存失败，未覆盖原位置", level: .error)
            return .failed
        }
    }

    func load(for bookId: String) async -> CoreTextReadingPosition? {
        loadSync(for: bookId)
    }

    func loadSync(for bookId: String) -> CoreTextReadingPosition? {
        loadSync(for: bookId, readerLease: nil)
    }

    func load(for bookId: String, readerLease: ReaderLease) async -> CoreTextReadingPosition? {
        loadSync(for: bookId, readerLease: readerLease)
    }

    func loadSync(for bookId: String, readerLease: ReaderLease?) -> CoreTextReadingPosition? {
        do {
            let record: StoredPosition?
            if let readerLease {
                record = try Self.positionWriteLock.withLock {
                    let key = readerKey(for: bookId)
                    guard readerLease.key == key else { return nil }
                    let current = try readStoredPosition(for: bookId)
                    // 只有阅读器真正恢复的位置能建立首写基准，书架查询不能替它确认外部变更。
                    if Self.activeReaders[key]?.lastPublished != current {
                        Self.activeReaders[key]?.latestWriter = nil
                        Self.activeReaders[key]?.lastPublished = current
                    }
                    return current
                }
            } else {
                record = try readStoredPosition(for: bookId)
            }
            guard let saved = record else { return nil }
            if ConvertedTextVersions.shared.version(for: bookId) != nil,
               !ConvertedTextVersions.shared.indexesReadText(saved.textVersion, bookId: bookId) {
                AppLogger.cache("[ConvertedText] 已跳过其他正文版本的位置", level: .notice)
                return nil
            }
            return ReadingPositionSyncItem(bookId: bookId, saved).position
        } catch {
            AppLogger.cache("[PositionStore] 位置读取失败", level: .error)
            return nil
        }
    }

    func confirmsPublication(for bookId: String, lease: ReaderLease) async -> Bool {
        withPositionWrite(for: bookId, failure: false) {
            let key = readerKey(for: bookId)
            guard lease.key == key, Self.activeReaders[key]?.latestWriter == lease.id else { return false }
            do {
                if let saved = try readStoredPosition(for: bookId),
                   saved == Self.activeReaders[key]?.lastPublished,
                   lease.textVersion == ConvertedTextVersions.shared.version(for: bookId) { return true }
            } catch {
                AppLogger.cache("[PositionStore] 无法核对已保存位置", level: .error)
            }
            Self.activeReaders[key]?.latestWriter = nil
            return false
        }
    }

    /// Only the chapter ordinal is needed for the unread count. Do not log
    /// ordinary absence or reinterpret a corrupt file as a verified position.
    func savedChapter(for bookId: String) -> Int? {
        do {
            return try readStoredPosition(for: bookId)?.spineIndex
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
    fileprivate struct StoredPosition: Codable, Equatable {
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
        guard let saved = try readStoredPosition(for: bookID.uuidString) else { return nil }
        return FolderSyncPositionRecord(item: ReadingPositionSyncItem(bookId: bookID.uuidString, saved),
                                        txtProof: saved.folderTXTProof)
    }

    private func readStoredPosition(for bookId: String) throws -> StoredPosition? {
        let url = fileURL(for: bookId)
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
        try validate(ReadingPositionSyncItem(bookId: bookId, saved))
        return saved
    }

    private func validate(_ item: ReadingPositionSyncItem) throws {
        guard item.spineIndex >= 0, item.charOffset >= 0,
              item.translationOffset.map({ $0 >= 0 }) ?? true else {
            throw CocoaError(.fileReadCorruptFile)
        }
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
        withPositionWrite(for: bookID.uuidString, failure: FolderSyncPositionReceipt.writeFailed) {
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
        withPositionWrite(for: bookID.uuidString, failure: FolderSyncPositionReceipt.writeFailed) {
            guard expected.proof == actualProof,
                  actualProof.verifies(expected.item, assetSHA256: actualProof.identity.assetSHA256) else {
                return .txtCoordinatesUnverified
            }
            let key = readerKey(for: bookID.uuidString)
            guard readerLease.key == key, Self.activeReaders[key]?.count == 1 else { return .activeReader }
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
        withPositionWrite(for: bookID.uuidString, failure: FolderSyncPositionReceipt.writeFailed) {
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
        let readerCount = Self.activeReaders[readerKey(for: bookID.uuidString)]?.count ?? 0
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
            guard try readFolderSyncRecord(bookID: bookID) == FolderSyncPositionRecord(item: item, txtProof: txtProof) else {
                return .writeFailed
            }
            Self.activeReaders[readerKey(for: bookID.uuidString)]?.lastPublished = stored
            return .applied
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
        var written = 0
        for item in items {
            do {
                written += try withPositionWrite(for: item.bookId, failure: 0) {
                    let key = readerKey(for: item.bookId)
                    try validate(item)
                    guard !Task.isCancelled,
                          ConvertedTextVersions.shared.indexesReadText(item.textVersion, bookId: item.bookId)
                    else { return 0 }
                    if let saved = try readStoredPosition(for: item.bookId) {
                        if ReadingPositionSyncItem(bookId: item.bookId, saved) == item { return 0 }
                        if (saved.textVersion ?? ConvertedTextVersions.unstamped) != (item.textVersion ?? ConvertedTextVersions.unstamped) {
                            AppLogger.cache("[ConvertedText] synced position of another text version kept apart bookId=\(item.bookId) saved=\(saved.textVersion.map(String.init) ?? "none") synced=\(item.textVersion.map(String.init) ?? "none")", level: .notice)
                            return 0
                        }
                    }
                    let stored = StoredPosition(item.position, countsPictures: item.countsPictures, textVersion: item.textVersion)
                    try encoder.encode(stored).write(to: fileURL(for: item.bookId), options: .atomic)
                    Self.activeReaders[key]?.lastPublished = stored
                    Self.activeReaders[key]?.latestWriter = nil
                    AppLogger.cache("[ProgressTrace][PositionStore] synced bookId=\(item.bookId) spine=\(item.spineIndex) charOffset=\(item.charOffset)")
                    return 1
                }
            } catch {
                let failure = error as NSError
                AppLogger.cache("[PositionSync] synced position not applied domain=\(failure.domain) code=\(failure.code)", level: .error)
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
