import Foundation
import Observation

enum FolderSyncStatus: Equatable {
    case idle, ready, published, restored, permissionRequired, newerFormat, pending, failed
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
    private var bookmark: Data?
    private(set) var isBusy = false
    private(set) var snapshots: [FolderSyncManifest] = []
    private(set) var pendingCount = 0
    private(set) var hasNewerFormat = false
    private(set) var status: FolderSyncStatus = .idle
    private(set) var lastRestore: [FolderSyncRestoreSummary] = []
    var isBound: Bool { bookmark != nil }

    init() { bookmark = UserDefaults.standard.data(forKey: Self.bookmarkKey) }

    static func bookmark(for url: URL) throws -> Data { try FolderSyncDisk.bookmark(for: url) }

    func bind(bookmark candidate: Data) async {
        guard !isBusy else { return }
        // The picker has already created the capability. Persist even if the provider
        // is still hydrating content, and never show the previous folder's inventory.
        isBusy = true
        defer { isBusy = false }
        bookmark = candidate
        UserDefaults.standard.set(candidate, forKey: Self.bookmarkKey)
        snapshots = []
        pendingCount = 0
        hasNewerFormat = false
        lastRestore = []
        do { apply(try await readInventory(candidate)) }
        catch { fail(error) }
    }

    func forget() {
        guard !isBusy else { return }
        bookmark = nil
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        snapshots = []
        pendingCount = 0
        hasNewerFormat = false
        lastRestore = []
        status = .idle
    }

    func refresh() async {
        guard !isBusy, let bookmark else { return }
        isBusy = true
        defer { isBusy = false }
        do { apply(try await readInventory(bookmark)) }
        catch { fail(error) }
    }

    func export(bookIDs: [UUID], store: BookStore) async {
        guard !isBusy, let bookmark, !bookIDs.isEmpty,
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
            _ = try await Task.detached {
                try FolderSyncDisk.withFolder(bookmark: bookmark, writing: true) { try FolderSyncDisk.publish(prepared, in: $0) }
            }.value
            apply(try await readInventory(bookmark))
            if status == .ready { status = .published }
        } catch { fail(error) }
        if let staging { await Task.detached { FolderSyncDisk.removeStaging(staging) }.value }
    }

    func restore(snapshot: FolderSyncManifest, store: BookStore, replacePosition: Bool = false) async {
        guard !isBusy, let bookmark, snapshots.contains(snapshot) else { return }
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
                    let result = try await FolderSyncLibraryAdapter.restore(item.book, stagedURL: item.stagedURL, store: store, replacePosition: replacePosition)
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
        try await Task.detached {
            try FolderSyncDisk.withFolder(bookmark: bookmark, writing: false) { try FolderSyncDisk.inventory(in: $0) }
        }.value
    }

    private func apply(_ inventory: FolderSyncInventory) {
        snapshots = inventory.snapshots
        pendingCount = inventory.pendingCount
        hasNewerFormat = inventory.hasNewerFormat
        status = inventory.hasNewerFormat ? .newerFormat : (pendingCount > 0 ? .pending : .ready)
    }

    private func fail(_ error: Error) {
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
