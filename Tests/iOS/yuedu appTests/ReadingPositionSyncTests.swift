import Foundation
import Testing
@testable import yuedu_app

/// Feedback #6's other half: text readers restore only from the position store, which iCloud
/// never carried, so a book read to 15% on the iPhone opened at its first chapter on the iPad
/// however the shelf record merged. These run two devices' position folders through the merge
/// `ICloudSyncManager` runs on the "reading_positions_v1" record.
@Suite("Reading position sync", .serialized)
struct ReadingPositionSyncTests {
    private let lastSync = Date(timeIntervalSince1970: 1_700_000_000)

    private final class Device {
        let folder: URL
        let store: JSONFileReadingPositionStore
        var shadow: [String: SyncShadowEntry] = [:]

        init() throws {
            folder = FileManager.default.temporaryDirectory
                .appendingPathComponent("ReadingPositionSyncTests-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            store = JSONFileReadingPositionStore(baseURL: folder)
        }

        deinit { try? FileManager.default.removeItem(at: folder) }

        /// Saves as a reader does, at `date` on this device's clock.
        func read(_ bookId: String, to position: CoreTextReadingPosition, at date: Date) async throws {
            await store.save(position, for: bookId)
            try FileManager.default.setAttributes([.modificationDate: date],
                                                  ofItemAtPath: folder.appendingPathComponent("\(bookId).json").path)
        }
    }

    private func hash(_ item: ReadingPositionSyncItem) -> String { ICloudSyncManager.stableHash(item) }

    /// One device's sync against the cloud's records, as `mergeReadingPositions` runs it.
    private func sync(_ device: Device, cloud: inout [SyncRecord<ReadingPositionSyncItem>], now: Date)
        -> (written: Int, shouldApply: Bool) {
        let saved = device.store.syncItems()
        let savedAt = Dictionary(saved.map { ($0.item.bookId, $0.savedAt) }, uniquingKeysWith: { max($0, $1) })
        let result = ICloudSyncManager.resolveMerge(
            local: saved.map(\.item),
            remote: cloud,
            shadow: device.shadow,
            id: { $0.bookId },
            hash: hash,
            fallbackUpdatedAt: { savedAt[$0.bookId] ?? .distantPast },
            firstMergeKeepsRemote: ICloudSyncManager.unsyncedPositionYieldsToCloud,
            now: now
        )
        let written = result.shouldApplyLocally ? device.store.applySyncItems(result.values) : 0
        device.shadow = result.shadow
        cloud = ICloudSyncManager.cloudSyncRecords(values: result.values, shadow: result.shadow, id: { $0.bookId })
            .map { SyncRecord(id: $0.id, value: $0.value, updatedAt: $0.updatedAt, deleted: $0.deleted) }
        return (written, result.shouldApplyLocally)
    }

    @Test func aPositionReadOnOneDeviceOpensThereOnTheOther() async throws {
        let iPhone = try Device()
        let iPad = try Device()
        let bookId = UUID().uuidString
        try await iPad.read(bookId, to: .chapterStart(0), at: lastSync)
        let fifteenPercent = CoreTextReadingPosition(spineIndex: 7, charOffset: 1_204)
        try await iPhone.read(bookId, to: fifteenPercent, at: lastSync.addingTimeInterval(3_600))

        var cloud: [SyncRecord<ReadingPositionSyncItem>] = []
        _ = sync(iPad, cloud: &cloud, now: lastSync.addingTimeInterval(60))
        _ = sync(iPhone, cloud: &cloud, now: lastSync.addingTimeInterval(4_000))
        let iPadBack = sync(iPad, cloud: &cloud, now: lastSync.addingTimeInterval(8_000))

        #expect(iPadBack.written == 1)
        #expect(iPad.store.loadSync(for: bookId) == fifteenPercent, "the iPad's reader restores the iPhone's place")
        #expect(iPad.store.countsPictures(for: bookId), "stamped as the iPhone saved it, so not moved again")

        // The next sync on either device finds nothing to apply: no ping-pong.
        #expect(!sync(iPad, cloud: &cloud, now: lastSync.addingTimeInterval(9_000)).shouldApply)
        #expect(!sync(iPhone, cloud: &cloud, now: lastSync.addingTimeInterval(9_500)).shouldApply)
        #expect(iPhone.store.loadSync(for: bookId) == fifteenPercent)
    }

    @Test func aPositionReadLaterHereStillWins() async throws {
        let iPhone = try Device()
        let iPad = try Device()
        let bookId = UUID().uuidString
        try await iPhone.read(bookId, to: CoreTextReadingPosition(spineIndex: 7, charOffset: 1_204),
                              at: lastSync.addingTimeInterval(3_600))
        var cloud: [SyncRecord<ReadingPositionSyncItem>] = []
        _ = sync(iPhone, cloud: &cloud, now: lastSync.addingTimeInterval(3_700))
        _ = sync(iPad, cloud: &cloud, now: lastSync.addingTimeInterval(3_800))

        let further = CoreTextReadingPosition(spineIndex: 9, charOffset: 20)
        try await iPad.read(bookId, to: further, at: lastSync.addingTimeInterval(5_000))
        _ = sync(iPad, cloud: &cloud, now: lastSync.addingTimeInterval(5_100))
        _ = sync(iPhone, cloud: &cloud, now: lastSync.addingTimeInterval(5_200))
        #expect(iPhone.store.loadSync(for: bookId) == further)
        #expect(iPad.store.loadSync(for: bookId) == further)
    }

    /// FB-179: reinstalled, the reader opened a book before its position arrived and saved
    /// chapter 1 just now. The first merge on the fresh install (no shadow) must not let that
    /// newer file go up over the place read before.
    @Test func aReinstalledDeviceTakesTheCloudsPlaceOverTheChapterItOpenedAt() async throws {
        let bookId = UUID().uuidString
        let place = CoreTextReadingPosition(spineIndex: 40, charOffset: 512)
        var cloud = [SyncRecord(
            id: bookId,
            value: ReadingPositionSyncItem(bookId: bookId, position: place, countsPictures: true),
            updatedAt: lastSync,
            deleted: false
        )]
        let reinstalled = try Device()
        try await reinstalled.read(bookId, to: .chapterStart(0), at: lastSync.addingTimeInterval(86_400))

        let first = sync(reinstalled, cloud: &cloud, now: lastSync.addingTimeInterval(86_460))
        #expect(first.shouldApply)
        #expect(reinstalled.store.loadSync(for: bookId) == place, "the reader restores the synced place")
        #expect(cloud.first { $0.id == bookId }?.value?.spineIndex == 40, "the cloud keeps it")

        // Read on from there: the device has a shadow now, and newest-wins is back.
        let further = CoreTextReadingPosition(spineIndex: 41, charOffset: 0)
        try await reinstalled.read(bookId, to: further, at: lastSync.addingTimeInterval(90_000))
        _ = sync(reinstalled, cloud: &cloud, now: lastSync.addingTimeInterval(90_060))
        #expect(cloud.first { $0.id == bookId }?.value?.spineIndex == 41)
    }

    @Test("损坏的位置文件不能当成未读并覆盖")
    func damagedPositionSurvivesReaderSave() async throws {
        let device = try Device()
        let key = UUID().uuidString
        let url = device.folder.appendingPathComponent("\(key).json")
        let damaged = Data("{".utf8)
        try damaged.write(to: url)
        let failed = await device.store.save(.chapterStart(0), for: key, folderTXTProof: nil)
        #expect(failed == .failed)
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test("区分首次写入、过期、无效坐标和无法写入的目录")
    func saveReceiptsReflectDiskAndGeneration() async throws {
        let device = try Device()
        let key = UUID().uuidString
        let store = device.store
        let lease = store.retainReaderLease(for: key)
        let old = lease.advanceSaveGeneration()
        let current = lease.advanceSaveGeneration()
        let exact = CoreTextReadingPosition(spineIndex: 2, charOffset: 8, translationOffset: 4)
        let saved = await store.save(exact, for: key, folderTXTProof: nil, readerLease: lease, expectedGeneration: current)
        #expect(saved == .saved)
        let late = await store.save(.chapterStart(1), for: key, folderTXTProof: nil, readerLease: lease, expectedGeneration: old)
        #expect(late == .conflict)
        let invalid = await store.save(.chapterStart(-1), for: key, folderTXTProof: nil)
        #expect(invalid == .failed)
        #expect(store.loadSync(for: key) == exact)
        let missing = JSONFileReadingPositionStore(baseURL: device.folder.appendingPathComponent("missing"))
        let failed = await missing.save(exact, for: key, folderTXTProof: nil)
        #expect(failed == .failed)
        #expect(missing.loadSync(for: key) == nil)
    }

    @Test("云端位置提交后，阅读器的旧防抖任务不能覆盖它")
    func syncApplyRetiresAnOlderReaderSave() async throws {
        let device = try Device()
        let key = UUID().uuidString
        let store = device.store
        let local = CoreTextReadingPosition(spineIndex: 2, charOffset: 40)
        let remote = CoreTextReadingPosition(spineIndex: 8, charOffset: 90)
        _ = await store.save(local, for: key)
        let lease = store.retainReaderLease(for: key)
        let generation = lease.advanceSaveGeneration()

        #expect(store.applySyncItems([
            ReadingPositionSyncItem(bookId: key, position: remote, countsPictures: true)
        ]) == 1)
        let delayed = await store.save(local, for: key, folderTXTProof: nil,
                                       readerLease: lease, expectedGeneration: generation)
        #expect(delayed == .conflict)
        #expect(store.loadSync(for: key) == remote)
    }

    @Test("迁移不得覆盖期间新写入的位置，也不能重复迁移已计入图片的位置")
    func migrationMustReplaceTheObservedPosition() async throws {
        let device = try Device()
        let key = UUID().uuidString
        let original = CoreTextReadingPosition.chapterStart(2)
        let newer = CoreTextReadingPosition.chapterStart(4)
        await device.store.save(newer, for: key)
        #expect(!(await device.store.replacePosition(original, with: .chapterStart(3), for: key)))
        #expect(!(await device.store.replacePosition(newer, with: .chapterStart(5), for: key,
                                                     requiresUncountedPictures: true)))
        #expect(device.store.loadSync(for: key) == newer)
        #expect(await device.store.replacePosition(newer, with: .chapterStart(6), for: key))
        #expect(device.store.loadSync(for: key) == .chapterStart(6))
    }

    @Test("首次保存前，另一进程写入的首条进度仍受保护")
    func otherProcessCreatesFirstPosition() async throws {
        let device = try Device()
        let external = try Device()
        let key = UUID().uuidString
        let lease = device.store.retainReaderLease(for: key)
        let generation = lease.advanceSaveGeneration()
        let expected = CoreTextReadingPosition(spineIndex: 0, charOffset: 501)
        await external.store.save(expected, for: key)
        try FileManager.default.copyItem(at: external.folder.appendingPathComponent(key + ".json"),
                                         to: device.folder.appendingPathComponent(key + ".json"))
        let delayed = await device.store.save(.chapterStart(1), for: key, folderTXTProof: nil,
                                              readerLease: lease, expectedGeneration: generation)
        #expect(delayed == .conflict)
        #expect(device.store.loadSync(for: key) == expected)
    }

    @Test("宿主进程占用同书写锁时，保存、同步和恢复都不能写入",
          .enabled(if: FileManager.default.fileExists(atPath: URL.applicationSupportDirectory
            .appendingPathComponent("lock-check-9EF6E5B1-4542-48A9-85E3-0E53D9C5BDA7/armed").path)))
    func hostHoldsBookLock() async throws {
        let id = try #require(UUID(uuidString: "9EF6E5B1-4542-48A9-85E3-0E53D9C5BDA7"))
        let root = URL.applicationSupportDirectory.appendingPathComponent("lock-check-" + id.uuidString)
        let name = try String(contentsOf: root.appendingPathComponent("armed"), encoding: .utf8)
        try #require(!name.isEmpty && name.allSatisfy { $0.isLetter || $0.isNumber || $0 == "-" })
        let folder = root.appendingPathComponent(name)
        let store = JSONFileReadingPositionStore(baseURL: folder)
        let item = ReadingPositionSyncItem(bookId: id.uuidString, position: .chapterStart(3))
        let receipt = await store.save(.chapterStart(1), for: id.uuidString, folderTXTProof: nil)
        #expect(receipt != .saved)
        #expect(store.applySyncItems([item]) == 0)
        #expect(store.restoreFolderSyncItem(item, bookID: id, replaceExisting: true) == .writeFailed)
        #expect(store.loadSync(for: id.uuidString) == nil)
        let other = UUID().uuidString
        #expect(await store.save(.chapterStart(2), for: other, folderTXTProof: nil) == .saved)
    }

    @Test("打开后正文版本变化，旧窗口的进度不能冒充新版位置")
    func lateSaveAfterTextRevisionChange() async throws {
        let device = try Device()
        let key = UUID().uuidString
        let versions = ConvertedTextVersions.shared
        defer { versions.set(nil, for: key) }
        versions.set(1, for: key)
        let store = device.store
        await store.save(.init(spineIndex: 0, charOffset: 8), for: key)
        let lease = store.retainReaderLease(for: key)
        let generation = lease.advanceSaveGeneration()
        let file = device.folder.appendingPathComponent(key + ".json")
        let before = try Data(contentsOf: file)
        versions.set(2, for: key)
        let result = await store.save(.init(spineIndex: 0, charOffset: 19), for: key, folderTXTProof: nil,
                                      readerLease: lease, expectedGeneration: generation)
        #expect(result == .conflict)
        #expect(try Data(contentsOf: file) == before)
        #expect(store.loadSync(for: key) == nil)
    }

    @Test("独立写入者已经原子替换进度文件，旧保存不得覆盖它")
    func lateSaveAfterExternalReplacement() async throws {
        let device = try Device()
        let external = try Device()
        let key = UUID().uuidString
        let store = device.store
        let lease = store.retainReaderLease(for: key)
        let first = lease.advanceSaveGeneration()
        let old = CoreTextReadingPosition(spineIndex: 0, charOffset: 8)
        let newer = CoreTextReadingPosition(spineIndex: 0, charOffset: 501)
        let initial = await store.save(old, for: key, folderTXTProof: nil, readerLease: lease, expectedGeneration: first)
        try #require(initial == .saved)
        let generation = lease.advanceSaveGeneration()
        await external.store.save(newer, for: key)
        let replacement = try Data(contentsOf: external.folder.appendingPathComponent(key + ".json"))
        let target = device.folder.appendingPathComponent(key + ".json")
        try replacement.write(to: target, options: .atomic)
        try #require(JSONFileReadingPositionStore(baseURL: device.folder).loadSync(for: key) == newer)
        let delayed = await store.save(.init(spineIndex: 0, charOffset: 19), for: key, folderTXTProof: nil,
                                       readerLease: lease, expectedGeneration: generation)
        #expect(delayed == .conflict)
        #expect(try Data(contentsOf: target) == replacement)
        #expect(store.loadSync(for: key) == newer)
    }

    @Test("同步不能把损坏的位置文件当成缺失并替换")
    func damagedPositionSurvivesSyncApply() throws {
        let device = try Device()
        let key = UUID().uuidString
        let url = device.folder.appendingPathComponent("\(key).json")
        let damaged = Data("{".utf8)
        try damaged.write(to: url)
        let remote = ReadingPositionSyncItem(bookId: key, position: .chapterStart(3), countsPictures: true)
        #expect(device.store.applySyncItems([remote]) == 0)
        #expect(try Data(contentsOf: url) == damaged)
    }

    @Test("同步位置拒绝无效坐标且不创建不可读记录")
    func invalidSyncedPositionIsRejected() throws {
        let device = try Device()
        let key = UUID().uuidString
        let invalid = ReadingPositionSyncItem(bookId: key, position: .chapterStart(-1), countsPictures: true)
        #expect(device.store.applySyncItems([invalid]) == 0)
        #expect(device.store.loadSync(for: key) == nil)
    }

    @Test func onlyBookPositionFilesAreSynced() async throws {
        let device = try Device()
        let bookId = UUID().uuidString
        try await device.read(bookId, to: CoreTextReadingPosition(spineIndex: 2, charOffset: 5, translationOffset: 9), at: lastSync)
        try Data("{}".utf8).write(to: device.folder.appendingPathComponent("\(bookId).txt-reindex.json"))

        let items = device.store.syncItems()
        #expect(items.map(\.item) == [ReadingPositionSyncItem(
            bookId: bookId, position: CoreTextReadingPosition(spineIndex: 2, charOffset: 5, translationOffset: 9),
            countsPictures: true
        )])
        #expect(items.first?.savedAt == lastSync)
    }

    @Test func aPositionOfAnotherTextVersionIsKeptApart() async throws {
        let device = try Device()
        let bookId = UUID().uuidString
        let mine = ReadingPositionSyncItem(bookId: bookId, position: .chapterStart(3), countsPictures: true, textVersion: 2)
        #expect(device.store.applySyncItems([mine]) == 1)
        let other = ReadingPositionSyncItem(bookId: bookId, position: .chapterStart(8), countsPictures: true, textVersion: 1)
        #expect(device.store.applySyncItems([other]) == 0)
        #expect(device.store.syncItems().map(\.item) == [mine])
    }

    @Test("本机已打开新版正文，即使没有位置文件也不能接受旧正文的同步位置")
    func firstIncomingPositionMustIndexCurrentText() throws {
        let device = try Device()
        let key = UUID().uuidString
        let versions = ConvertedTextVersions.shared
        versions.set(2, for: key)
        defer { versions.set(nil, for: key) }
        let item = ReadingPositionSyncItem(bookId: key, position: .chapterStart(3), textVersion: 1)
        #expect(device.store.applySyncItems([item]) == 0)
        #expect(device.store.syncItems().isEmpty)
        let valid = ReadingPositionSyncItem(bookId: key, position: .chapterStart(1), textVersion: 2)
        #expect(device.store.applySyncItems([valid]) == 1)
        #expect(device.store.loadSync(for: key) == valid.position)
    }

    @Test("已取消的后台保存不能覆盖最近位置")
    func cancelledSaveDoesNotReplacePosition() async throws {
        let device = try Device()
        let store = device.store
        let key = UUID().uuidString
        await store.save(.chapterStart(4), for: key)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await store.save(.chapterStart(1), for: key, folderTXTProof: nil)
        }
        #expect(await task.value != .saved)
        #expect(store.loadSync(for: key) == .chapterStart(4))
    }

    @Test("首次同步的进度保护不把另一正文版本的位置覆盖到当前版本")
    func firstSyncKeepsDifferentTextVersionsApart() {
        let bookId = UUID().uuidString
        let current = ReadingPositionSyncItem(bookId: bookId, position: .chapterStart(3), countsPictures: true, textVersion: 2)
        let previous = ReadingPositionSyncItem(bookId: bookId, position: .chapterStart(8), countsPictures: true, textVersion: 1)
        let result = ICloudSyncManager.resolveMerge(local: [current],
            remote: [SyncRecord(id: bookId, value: previous, updatedAt: lastSync, deleted: false)], shadow: [:],
            id: { $0.bookId }, hash: hash, fallbackUpdatedAt: { _ in lastSync.addingTimeInterval(60) },
            firstMergeKeepsRemote: ICloudSyncManager.unsyncedPositionYieldsToCloud)
        #expect(result.values == [current])
        #expect(!result.shouldApplyLocally)
    }

    @Test func anUnstampedPositionArrivesUnstamped() throws {
        let device = try Device()
        let bookId = UUID().uuidString
        let unstamped = ReadingPositionSyncItem(bookId: bookId, position: CoreTextReadingPosition(spineIndex: 1, charOffset: 40))
        #expect(device.store.applySyncItems([unstamped]) == 1)
        #expect(!device.store.countsPictures(for: bookId), "moved once on this device, as on the one that saved it")
        #expect(device.store.applySyncItems([unstamped]) == 0, "already saved as it is")
    }
}
