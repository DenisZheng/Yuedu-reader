import Foundation
import Observation

enum FolderSyncStatus: Equatable {
    case idle, ready, published, publishedRefreshFailed, restored, permissionRequired, newerFormat, pending, failed
}

/// Persist an acknowledged local publication until a refreshed provider listing sees it.
/// A failed refresh cannot turn successful publication into permission to publish again.
struct FolderSyncPublicationReceipt: Sendable {
    private(set) var awaitingID: UUID?

    init(awaitingID: UUID? = nil) { self.awaitingID = awaitingID }
    mutating func record(_ id: UUID) { awaitingID = id }
    mutating func observe(_ inventory: FolderSyncInventory) {
        if let id = awaitingID, inventory.snapshots.contains(where: { $0.id == id }) {
            awaitingID = nil
        }
    }
}

struct FolderSyncRestoreSummary: Identifiable, Sendable {
    let book: FolderSyncBook
    let result: FolderSyncRestoreResult?
    var id: UUID { book.id }
}

/// A local capability grant, never carried in a snapshot or App Group.
@MainActor @Observable
final class FolderSyncSession {
    static let shared = FolderSyncSession()
    private static let bookmarkKey = "legado.folderSync.v1.bookmark"
    private static let folderLabelKey = "legado.folderSync.v1.folderLabel"
    private static let publicationKey = "legado.folderSync.v1.awaitingPublication"
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let inventoryReader: (@MainActor (Data) async throws -> FolderSyncInventory)?
    private var bookmark: Data?
    private(set) var folderLabel: String?
    // A grant change retires all previously prepared actions, even A → B → A.
    private(set) var bindingGeneration = UUID()
    private var publicationReceipt: FolderSyncPublicationReceipt
    var pendingPublishedID: UUID? { publicationReceipt.awaitingID }
    private(set) var isBusy = false
    private(set) var snapshots: [FolderSyncManifest] = []
    private(set) var pendingCount = 0
    private(set) var draftCount = 0
    private(set) var hasNewerFormat = false
    private(set) var status: FolderSyncStatus = .idle
    private(set) var lastRestore: [FolderSyncRestoreSummary] = []
    var isBound: Bool { bookmark != nil }

    init(defaults: UserDefaults = .standard,
         inventoryReader: (@MainActor (Data) async throws -> FolderSyncInventory)? = nil) {
        self.defaults = defaults
        self.inventoryReader = inventoryReader
        let savedBookmark = defaults.data(forKey: Self.bookmarkKey)
        bookmark = savedBookmark
        folderLabel = savedBookmark == nil ? nil : defaults.string(forKey: Self.folderLabelKey)
        let savedID = defaults.string(forKey: Self.publicationKey).flatMap { UUID(uuidString: $0) }
        publicationReceipt = FolderSyncPublicationReceipt(awaitingID: savedID)
    }

    static func bookmark(for url: URL) throws -> Data { try FolderSyncDisk.bookmark(for: url) }

    func bind(bookmark candidate: Data, label: String, expectedGeneration: UUID) async {
        guard !isBusy, expectedGeneration == bindingGeneration else { return }
        // The picker has already created the capability. Persist even if the provider
        // is still hydrating content, and never show the previous folder's inventory.
        isBusy = true
        defer { isBusy = false }
        bindingGeneration = UUID()
        bookmark = candidate
        folderLabel = label
        defaults.set(candidate, forKey: Self.bookmarkKey)
        defaults.set(label, forKey: Self.folderLabelKey)
        snapshots = []
        pendingCount = 0
        draftCount = 0
        // Bookmark byte equality cannot identify a folder across reauthorization.
        // Keep an outstanding receipt until its ID is seen or explicitly abandoned.
        hasNewerFormat = false
        lastRestore = []
        do { apply(try await readInventory(candidate)) }
        catch { fail(error) }
    }

    func forget(expectedGeneration: UUID) {
        guard !isBusy, expectedGeneration == bindingGeneration else { return }
        bindingGeneration = UUID()
        bookmark = nil
        folderLabel = nil
        defaults.removeObject(forKey: Self.bookmarkKey)
        defaults.removeObject(forKey: Self.folderLabelKey)
        snapshots = []
        pendingCount = 0
        draftCount = 0
        hasNewerFormat = false
        lastRestore = []
        status = .idle
    }

    /// Explicitly stop waiting for one specific receipt. This does not delete files
    /// or claim the previous publication failed. Require a new inventory before writing.
    func abandonPublication(id: UUID, expectedGeneration: UUID) {
        guard !isBusy, isBound, expectedGeneration == bindingGeneration, pendingPublishedID == id else { return }
        publicationReceipt = FolderSyncPublicationReceipt()
        persistPublicationReceipt()
        bindingGeneration = UUID()
        status = .idle
    }

    func refresh() async {
        guard !isBusy, let bookmark else { return }
        isBusy = true
        defer { isBusy = false }
        do { apply(try await readInventory(bookmark)) }
        catch { fail(error) }
    }

    func export(bookIDs: [UUID], store: BookStore, expectedGeneration: UUID) async {
        guard !isBusy, expectedGeneration == bindingGeneration, let bookmark,
              pendingPublishedID == nil, !bookIDs.isEmpty,
              bookIDs.count <= FolderSyncDisk.maxBooks, Set(bookIDs).count == bookIDs.count else { return }
        isBusy = true
        defer { isBusy = false }
        var staging: URL?
        do {
            // Read before first publication, including on re-sign/reinstall; unknown or pending blocks export.
            let inventory = try await readInventory(bookmark)
            apply(inventory)
            guard !inventory.hasNewerFormat else { throw FolderSyncFailure.newerFormat }
            guard inventory.pendingCount == 0 else { throw FolderSyncFailure.pending }
            let directory = try await Task.detached { try FolderSyncDisk.stagingDirectory() }.value
            staging = directory
            var items = [FolderSyncPreparedBook]()
            var bytes = 0
            for id in bookIDs {
                try Task.checkCancellation()
                let item = try await FolderSyncLibraryAdapter.prepareExport(bookID: id, store: store, stagingDirectory: directory)
                bytes += item.book.byteCount
                guard bytes <= FolderSyncDisk.maxSnapshotBytes else { throw FolderSyncFailure.limit }
                items.append(item)
            }
            let prepared = items
            let published = try await Task.detached {
                var localReceipt: FolderSyncManifest?
                do {
                    return try FolderSyncDisk.withFolder(bookmark: bookmark, writing: true) { root in
                        let manifest = try FolderSyncDisk.publish(prepared, in: root)
                        localReceipt = manifest
                        return manifest
                    }
                } catch {
                    // Coordination may report an error after the accessor returned.
                    // Keep the observed local ID; a later read must establish visibility.
                    if let localReceipt { return localReceipt }
                    throw error
                }
            }.value
            publicationReceipt.record(published.id)
            persistPublicationReceipt()
            do { apply(try await readInventory(bookmark)) }
            catch { status = .publishedRefreshFailed }
        } catch { fail(error) }
        if let staging { await Task.detached { FolderSyncDisk.removeStaging(staging) }.value }
    }

    func restore(snapshot: FolderSyncManifest, store: BookStore, replacePosition: Bool = false,
                 confirmedLegacyFiles: [UUID: String] = [:], expectedGeneration: UUID) async {
        guard !isBusy, expectedGeneration == bindingGeneration, let bookmark, snapshots.contains(snapshot) else { return }
        isBusy = true
        lastRestore = []
        defer { isBusy = false }
        var staging: URL?
        do {
            let directory = try await Task.detached { try FolderSyncDisk.stagingDirectory() }.value
            staging = directory
            let prepared = try await Task.detached {
                try FolderSyncDisk.withFolder(bookmark: bookmark, writing: false) { try FolderSyncDisk.stage(snapshot, from: $0, into: directory) }
            }.value
            var results = [FolderSyncRestoreSummary]()
            for item in prepared {
                do {
                    try Task.checkCancellation()
                    let result = try await FolderSyncLibraryAdapter.restore(item.book, stagedURL: item.stagedURL,
                        store: store, replacePosition: replacePosition, confirmedLegacyFilename: confirmedLegacyFiles[item.book.id])
                    results.append(FolderSyncRestoreSummary(book: item.book, result: result))
                } catch {
                    results.append(FolderSyncRestoreSummary(book: item.book, result: nil))
                    AppLogger.cache("[FolderSync] book restore failed", level: .error)
                }
            }
            lastRestore = results
            status = .restored
        } catch { fail(error) }
        if let staging { await Task.detached { FolderSyncDisk.removeStaging(staging) }.value }
    }

    private func readInventory(_ bookmark: Data) async throws -> FolderSyncInventory {
        if let inventoryReader { return try await inventoryReader(bookmark) }
        return try await Task.detached {
            try FolderSyncDisk.withFolder(bookmark: bookmark, writing: false) { try FolderSyncDisk.inventory(in: $0) }
        }.value
    }

    private func apply(_ inventory: FolderSyncInventory) {
        snapshots = inventory.snapshots
        pendingCount = inventory.pendingCount
        draftCount = inventory.draftCount
        hasNewerFormat = inventory.hasNewerFormat
        let hadReceipt = pendingPublishedID != nil
        publicationReceipt.observe(inventory)
        persistPublicationReceipt()
        if hasNewerFormat { status = .newerFormat }
        else if pendingPublishedID != nil { status = .publishedRefreshFailed }
        else if pendingCount > 0 { status = .pending }
        else { status = hadReceipt ? .published : .ready }
    }

    private func persistPublicationReceipt() {
        if let id = pendingPublishedID { defaults.set(id.uuidString, forKey: Self.publicationKey) }
        else { defaults.removeObject(forKey: Self.publicationKey) }
    }

    private func fail(_ error: Error) {
        if pendingPublishedID != nil {
            status = .publishedRefreshFailed
            return
        }
        // No file names, bookmark contents, title or raw provider errors in logs.
        switch error {
        case FolderSyncFailure.permissionRequired: status = .permissionRequired
        case FolderSyncFailure.newerFormat: hasNewerFormat = true; status = .newerFormat
        case FolderSyncFailure.pending: status = .pending
        default: status = .failed
        }
        AppLogger.cache("[FolderSync] operation unsuccessful", level: .error)
    }
}
