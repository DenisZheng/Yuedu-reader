import CryptoKit
import Foundation
import Darwin

/// Independent file transport. No CloudKit, private container, account or network API.
/// The manifest is a local publication boundary only; other devices must verify every asset.
struct FolderSyncManifest: Codable, Equatable, Identifiable, Sendable {
    let format: Int
    let id: UUID
    let created: Date
    let books: [FolderSyncBook]
}

enum FolderSyncFailure: Error {
    case permissionRequired, newerFormat, pending, invalid, limit, integrity
}

struct FolderSyncInventory: Sendable {
    let snapshots: [FolderSyncManifest]
    let pendingCount: Int
    let draftCount: Int
    let hasNewerFormat: Bool
}

enum FolderSyncDisk {
    static let namespace = "LegadoPro-FolderSync-v1"
    static let prefix = "LegadoPro-FolderSync-v"
    static let maxManifestBytes = 1024 * 1024
    static let maxBooks = 128
    static let maxBookBytes = 512 * 1024 * 1024
    static let maxSnapshotBytes = 2 * 1024 * 1024 * 1024
    static let maxSnapshots = 1024
    static let draftPrefix = "draft-"
    private static let marker = "format.json"
    private static let manifestName = "manifest.json"
    private static let version = 1
    private struct Envelope: Codable { let format: Int }

    static func bookmark(for url: URL) throws -> Data {
        guard url.startAccessingSecurityScopedResource() else { throw FolderSyncFailure.permissionRequired }
        defer { url.stopAccessingSecurityScopedResource() }
        return try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    static func withFolder<T>(bookmark: Data, writing: Bool, _ operation: (URL) throws -> T) throws -> T {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale, url.startAccessingSecurityScopedResource() else { throw FolderSyncFailure.permissionRequired }
        defer { url.stopAccessingSecurityScopedResource() }
        let coordinator = NSFileCoordinator(filePresenter: nil)
        var coordinationError: NSError?
        var result: Result<T, Error>?
        let accessor: (URL) -> Void = { coordinatedURL in
            result = Result { try requireDirectory(coordinatedURL); return try operation(coordinatedURL) }
        }
        if writing {
            coordinator.coordinate(writingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError, byAccessor: accessor)
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw FolderSyncFailure.pending }
        return try result.get()
    }

    static func stagingDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("legadopro-folder-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    static func removeStaging(_ url: URL) {
        do { try FileManager.default.removeItem(at: url) }
        catch { AppLogger.cache("[FolderSync] staging cleanup failed", level: .error) }
    }

    private static func requireDirectory(_ url: URL) throws {
        let attrs = try url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard attrs.isDirectory == true, attrs.isSymbolicLink == false else { throw FolderSyncFailure.invalid }
    }

    private static func requireRegularFile(_ url: URL) throws {
        let attrs = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .isUbiquitousItemKey, .ubiquitousItemDownloadingStatusKey])
        if attrs.isUbiquitousItem == true, attrs.ubiquitousItemDownloadingStatus == .notDownloaded {
            try FileManager.default.startDownloadingUbiquitousItem(at: url)
            throw FolderSyncFailure.pending
        }
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false else { throw FolderSyncFailure.invalid }
    }

    private static func createExclusiveDirectory(_ url: URL) throws {
        let status = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.mkdir(path, mode_t(S_IRWXU))
        }
        guard status == 0 else { throw FolderSyncFailure.invalid }
    }

    private static func children(_ url: URL) throws -> [URL] {
        try requireDirectory(url)
        return try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [])
    }

    private static func openRegularFile(_ url: URL) throws -> FileHandle {
        try requireRegularFile(url)
        let fd = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        }
        guard fd >= 0 else { throw FolderSyncFailure.pending }
        var info = stat()
        guard Darwin.fstat(fd, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            Darwin.close(fd)
            throw FolderSyncFailure.invalid
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func readBounded(_ url: URL, limit: Int) throws -> Data {
        let file = try openRegularFile(url)
        defer { file.closeFile() }
        var bytes = Data()
        while let chunk = try file.read(upToCount: min(64 * 1024, limit + 1 - bytes.count)), !chunk.isEmpty {
            bytes.append(chunk)
            guard bytes.count <= limit else { throw FolderSyncFailure.limit }
        }
        return bytes
    }

    private static func checkedEnvelope(_ bytes: Data) throws {
        // Decode only compatibility metadata before reading version-specific fields.
        let envelope = try JSONDecoder().decode(Envelope.self, from: bytes)
        if envelope.format > version { throw FolderSyncFailure.newerFormat }
        guard envelope.format == version else { throw FolderSyncFailure.invalid }
    }

    private static func validate(_ manifest: FolderSyncManifest) throws {
        guard manifest.format == version, !manifest.books.isEmpty, manifest.books.count <= maxBooks,
              Set(manifest.books.map(\.id)).count == manifest.books.count else { throw FolderSyncFailure.invalid }
        var total = 0
        for book in manifest.books {
            guard ["txt", "epub"].contains(book.suffix), book.title.utf8.count <= 4096,
                  book.author.utf8.count <= 4096, (1...maxBookBytes).contains(book.byteCount),
                  book.assetSHA256.utf8.count == 64,
                  book.assetSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw FolderSyncFailure.invalid }
            total += book.byteCount
            guard total <= maxSnapshotBytes else { throw FolderSyncFailure.limit }
            if let position = book.position {
                guard position.bookId == book.id.uuidString,
                      position.spineIndex >= 0, position.charOffset >= 0,
                      (position.translationOffset ?? 0) >= 0 else { throw FolderSyncFailure.invalid }
            }
        }
    }

    static func assetName(_ book: FolderSyncBook) -> String { "\(book.id.uuidString).\(book.suffix)" }

    private static func readManifest(_ url: URL, expectedID: UUID) throws -> FolderSyncManifest {
        let bytes = try readBounded(url, limit: maxManifestBytes)
        try checkedEnvelope(bytes)
        let manifest = try JSONDecoder().decode(FolderSyncManifest.self, from: bytes)
        guard manifest.id == expectedID else { throw FolderSyncFailure.invalid }
        try validate(manifest)
        return manifest
    }

    /// Read the entire visible namespace. Unreadable or incomplete entries never become an empty result.
    static func inventory(in root: URL) throws -> FolderSyncInventory {
        let roots = try children(root)
        let newer = roots.contains { $0.lastPathComponent.hasPrefix(prefix) && $0.lastPathComponent != namespace }
        guard let directory = roots.first(where: { $0.lastPathComponent == namespace }) else {
            return FolderSyncInventory(snapshots: [], pendingCount: 0, draftCount: 0, hasNewerFormat: newer)
        }
        let entries = try children(directory).filter { $0.lastPathComponent != ".DS_Store" }
        guard entries.count <= maxSnapshots + 1 else { throw FolderSyncFailure.limit }
        guard let header = entries.first(where: { $0.lastPathComponent == marker }) else { throw FolderSyncFailure.pending }
        do { try checkedEnvelope(readBounded(header, limit: maxManifestBytes)) }
        catch FolderSyncFailure.newerFormat { return FolderSyncInventory(snapshots: [], pendingCount: 0, draftCount: 0, hasNewerFormat: true) }
        var manifests = [FolderSyncManifest]()
        var pending = 0
        var drafts = 0
        var hasNewer = newer
        for entry in entries where entry.lastPathComponent != marker {
            let name = entry.lastPathComponent
            if name.hasPrefix(draftPrefix) {
                let raw = String(name.dropFirst(draftPrefix.count))
                if let id = UUID(uuidString: raw), id.uuidString == raw {
                    // Drafts are never restore candidates, even if their manifest arrived.
                    // They may belong to another actively writing device; leave them intact.
                    do { try requireDirectory(entry); drafts += 1 }
                    catch { pending += 1 }
                    continue
                }
            }
            guard let id = UUID(uuidString: entry.lastPathComponent), id.uuidString == entry.lastPathComponent else {
                pending += 1
                continue
            }
            do {
                try requireDirectory(entry)
                manifests.append(try readManifest(entry.appendingPathComponent(manifestName), expectedID: id))
            } catch FolderSyncFailure.newerFormat { hasNewer = true }
            catch { pending += 1 }
        }
        return FolderSyncInventory(snapshots: manifests.sorted { ($0.created, $0.id.uuidString) > ($1.created, $1.id.uuidString) }, pendingCount: pending, draftCount: drafts, hasNewerFormat: hasNewer)
    }

    /// Copies only the verified staging assets to a unique new directory; never replaces a snapshot.
    static func publish(_ prepared: [FolderSyncPreparedBook], in root: URL) throws -> FolderSyncManifest {
        let inventory = try inventory(in: root)
        guard !inventory.hasNewerFormat else { throw FolderSyncFailure.newerFormat }
        guard inventory.pendingCount == 0 else { throw FolderSyncFailure.pending }
        guard inventory.snapshots.count + inventory.draftCount < maxSnapshots else { throw FolderSyncFailure.limit }
        let manifest = FolderSyncManifest(format: version, id: UUID(), created: Date(), books: prepared.map(\.book))
        try validate(manifest)
        let bytes = try JSONEncoder().encode(manifest)
        guard bytes.count <= maxManifestBytes else { throw FolderSyncFailure.limit }
        let dir = root.appendingPathComponent(namespace, isDirectory: true)
        let roots = try children(root)
        if !roots.contains(where: { $0.lastPathComponent == namespace }) {
            // A failed first header write must not strand the actual namespace.
            let initializing = root.appendingPathComponent(".LegadoPro-FolderSync-init-\(UUID().uuidString)", isDirectory: true)
            try createExclusiveDirectory(initializing)
            try JSONEncoder().encode(Envelope(format: version)).write(to: initializing.appendingPathComponent(marker), options: .atomic)
            // Non-replacing move; a concurrent initializer wins rather than being overwritten.
            try FileManager.default.moveItem(at: initializing, to: dir)
        }
        try requireDirectory(dir)
        let target = dir.appendingPathComponent(manifest.id.uuidString, isDirectory: true)
        let draft = dir.appendingPathComponent(draftPrefix + manifest.id.uuidString, isDirectory: true)
        try createExclusiveDirectory(draft)
        for item in prepared {
            try requireRegularFile(item.stagedURL)
            try copyVerified(item.book, from: item.stagedURL, to: draft.appendingPathComponent(assetName(item.book)))
        }
        try bytes.write(to: draft.appendingPathComponent(manifestName), options: .atomic)
        // Publish a unique final directory only after all local writes. This is not
        // a cross-device atomicity promise: receivers still verify every asset.
        try FileManager.default.moveItem(at: draft, to: target)
        return manifest
    }

    /// Re-read selected immutable manifest and verify every staged asset before any local store change.
    static func stage(_ selected: FolderSyncManifest, from root: URL, into staging: URL) throws -> [FolderSyncPreparedBook] {
        let dir = root.appendingPathComponent(namespace, isDirectory: true)
        try requireDirectory(dir)
        try checkedEnvelope(readBounded(dir.appendingPathComponent(marker), limit: maxManifestBytes))
        let target = dir.appendingPathComponent(selected.id.uuidString, isDirectory: true)
        try requireDirectory(target)
        let manifest = try readManifest(target.appendingPathComponent(manifestName), expectedID: selected.id)
        guard manifest == selected else { throw FolderSyncFailure.integrity }
        return try manifest.books.map { book in
            let name = assetName(book)
            let destination = staging.appendingPathComponent(name)
            try copyVerified(book, from: target.appendingPathComponent(name), to: destination)
            return FolderSyncPreparedBook(book: book, stagedURL: destination)
        }
    }

    private static func copyVerified(_ book: FolderSyncBook, from source: URL, to destination: URL) throws {
        // Destination is a new, operation-owned directory; O_EXCL refuses existing names.
        let input = try openRegularFile(source)
        defer { input.closeFile() }
        let fd = destination.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
        }
        guard fd >= 0 else { throw FolderSyncFailure.invalid }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var digest = SHA256()
        var count = 0
        while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            count += chunk.count
            guard count <= book.byteCount else { throw FolderSyncFailure.integrity }
            digest.update(data: chunk)
            try output.write(contentsOf: chunk)
        }
        let hash = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard count == book.byteCount, hash == book.assetSHA256 else { throw FolderSyncFailure.integrity }
        try output.synchronize()
        try output.close()
    }
}
