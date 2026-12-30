import CryptoKit
import Foundation
import UIKit

/// Fork 自己的分类、版本化 WebDAV 备份（对齐 Legado 按日期保存多份备份、恢复时选择历史版本）。
///
/// 远端布局：`/readerfork-dev/backups/<yyyyMMdd'T'HHmmss'Z'-设备8位-随机6位>/{分类}.json` + `manifest.json`。
/// manifest 最后上传，是该版本完整的提交标记；没有可解析 manifest 的目录不列出、不能恢复，
/// 所以上传中断只会留下不可见的残缺目录，不会被当成可用备份。
/// 不写原版 `/yuedu/` 路径，不迁移原版数据（ADR 0002）。
enum WebDAVBackupCategory: String, CaseIterable, Codable, Identifiable, Sendable {
    case bookSources, bookshelf, replaceRules, rss
    var id: String { rawValue }
    var fileName: String { rawValue + ".json" }
    var restoreRole: WebDAVRestoreJournal.Role? {
        switch self {
        case .bookSources: .bookSources
        case .bookshelf: .bookshelf
        case .replaceRules: .replaceRules
        case .rss: nil
        }
    }
    var titleKey: String {
        switch self {
        case .bookSources: "書源"
        case .bookshelf: "書架"
        case .replaceRules: "替換規則"
        case .rss: "RSS 訂閱"
        }
    }
}

struct WebDAVBackupManifest: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        var category: WebDAVBackupCategory
        var size: Int
        var sha256: String
    }
    static let currentFormat = 1
    var format: Int
    var name: String
    var created: Date
    var deviceName: String
    var appVersion: String
    var files: [Entry]
}

enum WebDAVBackupError: LocalizedError, Equatable {
    case nothingSelected, nothingToBackUp, invalidName, unsupportedFormat, corrupt(WebDAVBackupCategory?), tooLarge, insufficientSpace, rollbackFailed
    case previewTooLarge, previewExpired, epubMismatch, epubUnconfirmed
    var errorDescription: String? {
        switch self {
        case .epubMismatch: localized("EPUB 版本不符，已停止還原或備份。")
        case .epubUnconfirmed: localized("請先確認 EPUB 版本相同。")
        case .nothingSelected: localized("請至少選擇一個備份分類")
        case .nothingToBackUp: localized("所選分類在本機沒有資料")
        case .invalidName: localized("備份名稱無效")
        case .unsupportedFormat: localized("此備份由較新版本建立，無法還原")
        case .corrupt(let category):
            category.map { String(format: localized("備份檔案已損壞：%@"), localized($0.titleKey)) } ?? localized("備份清單已損壞")
        case .tooLarge: localized("備份檔案過大")
        case .previewTooLarge: localized("所選備份內容過大，請減少選取的分類。")
        case .previewExpired: localized("備份預覽已失效，請重新預覽。")
        case .insufficientSpace: localized("裝置空間不足，未修改任何資料")
        case .rollbackFailed: localized("還原失敗，原始資料副本已保留，請勿繼續同步")
        }
    }
}

enum WebDAVBackupLayout {
    static let root = "/readerfork-dev/backups/"
    static let maximumFileBytes = 64 * 1_024 * 1_024
    // 保留一份可还原的单类上限，但不让所有类别累积到四倍。
    static let maximumPreviewBytes = maximumFileBytes

    static func name(date: Date, deviceID: String, nonce: String = UUID().uuidString) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let device = deviceID.lowercased().filter { $0.isHexDigit }.prefix(8)
        let unique = nonce.lowercased().filter(\.isHexDigit).prefix(6)
        let suffix = unique.count == 6 ? String(unique) : "000000"
        return formatter.string(from: date) + "-" + String(device.count == 8 ? String(device) : "00000000") + "-" + suffix
    }

    /// 只接受自己生成的名字：防止服务器列表或篡改的manifest把路径带出备份目录。
    static func isValid(_ name: String) -> Bool {
        name.range(of: #"^\d{8}T\d{6}Z-[0-9a-f]{8}-[0-9a-f]{6}$"#, options: .regularExpression) != nil
    }

    static func directory(_ name: String) throws -> String {
        guard isValid(name) else { throw WebDAVBackupError.invalidName }
        return root + name + "/"
    }

    /// PROPFIND Depth:1 的 multistatus；畸形XML不能伪装成合法空列表，不解析外部实体。
    static func names(fromListing xml: Data) throws -> [String] {
        let parser = XMLParser(data: xml)
        let collector = Listing()
        parser.shouldProcessNamespaces = true
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = collector
        guard parser.parse(), collector.isMultistatus else { throw WebDAVBackupError.corrupt(nil) }
        return Array(Set(collector.names)).sorted(by: >)
    }

    private final class Listing: NSObject, XMLParserDelegate {
        var names: [String] = []
        var isMultistatus = false
        private var depth = 0
        private var hrefDepth: Int?
        private var href = ""
        func parser(_ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?, attributes: [String: String]) {
            depth += 1
            if depth == 1 { isMultistatus = name == "multistatus" && namespaceURI == "DAV:" }
            if name == "href", namespaceURI == "DAV:" { hrefDepth = depth; href = "" }
            if depth > 32 { parser.abortParsing() }
        }
        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard hrefDepth != nil else { return }
            href += string
            if href.utf8.count > 4096 { parser.abortParsing() }
        }
        func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
            defer { depth -= 1 }
            guard hrefDepth == depth else { return }
            hrefDepth = nil
            guard let path = URL(string: href.trimmingCharacters(in: .whitespacesAndNewlines))?.path,
                  let last = path.split(separator: "/").last.map(String.init), isValid(last) else { return }
            names.append(last)
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func decodeManifest(_ data: Data, expectedName: String) throws -> WebDAVBackupManifest {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let manifest: WebDAVBackupManifest
        do { manifest = try decoder.decode(WebDAVBackupManifest.self, from: data) }
        catch { throw WebDAVBackupError.corrupt(nil) }
        guard manifest.format <= WebDAVBackupManifest.currentFormat else { throw WebDAVBackupError.unsupportedFormat }
        guard manifest.format >= 1, manifest.name == expectedName, isValid(expectedName),
              !manifest.files.isEmpty, manifest.files.count <= WebDAVBackupCategory.allCases.count,
              manifest.deviceName.utf8.count <= 1024, manifest.appVersion.utf8.count <= 128,
              Set(manifest.files.map(\.category)).count == manifest.files.count,
              manifest.files.allSatisfy({ $0.size >= 0 && $0.size <= maximumFileBytes && $0.sha256.count == 64 && $0.sha256.allSatisfy(\.isHexDigit) })
        else { throw WebDAVBackupError.corrupt(nil) }
        return manifest
    }

    static func encodeManifest(_ manifest: WebDAVBackupManifest) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(manifest)
    }
}

enum WebDAVRestoreContents: Equatable, Sendable {
    struct UnverifiedEPUB: Identifiable, Equatable, Sendable {
        let id: UUID
        let title: String
    }

    case books(Int), booksWithUnverifiedEPUBs(Int, [UnverifiedEPUB]), bookSources(Int), rules(Int), rss(sources: Int, states: Int)
}

/// 只在内存中保存一次预览的数据；只有创建它的连接可以在确认后取出这些字节。
@MainActor final class WebDAVPreparedRestore {
    fileprivate struct Payload: Sendable {
        let staged: [(WebDAVBackupCategory, Data)]
        let local: any WebDAVBackupLocalData
    }

    let contents: [WebDAVBackupCategory: WebDAVRestoreContents]
    var unverifiedEPUBs: [WebDAVRestoreContents.UnverifiedEPUB] {
        if case .booksWithUnverifiedEPUBs(_, let books) = contents[.bookshelf] { return books }
        return []
    }
    fileprivate let version: String
    fileprivate let categories: Set<WebDAVBackupCategory>
    fileprivate let connection: UInt64
    private let owner: ObjectIdentifier
    private var payload: Payload?

    fileprivate init(contents: [WebDAVBackupCategory: WebDAVRestoreContents], version: String,
                     categories: Set<WebDAVBackupCategory>, connection: UInt64, owner: WebDAVManager, payload: Payload) {
        self.contents = contents
        self.version = version
        self.categories = categories
        self.connection = connection
        self.owner = ObjectIdentifier(owner)
        self.payload = payload
    }

    func matches(_ manager: WebDAVManager, version: String, categories: Set<WebDAVBackupCategory>) -> Bool {
        owner == ObjectIdentifier(manager) && connection == manager.connectionRevision && self.version == version
            && self.categories == categories && payload != nil
    }

    fileprivate func take(_ manager: WebDAVManager, version: String, categories: Set<WebDAVBackupCategory>) throws -> Payload {
        try Task.checkCancellation()
        guard matches(manager, version: version, categories: categories), let payload else { throw WebDAVBackupError.previewExpired }
        self.payload = nil
        return payload
    }
}

/// 本机数据读写的接缝：生产实现直接读写各 store；测试注入隔离实现，不碰真实书库。
protocol WebDAVBackupLocalData: Sendable {
    /// 本机没有该分类数据时返回 nil。
    func export(_ category: WebDAVBackupCategory) async throws -> Data?
    /// 只校验并返回快照数量，不修改本机。
    @discardableResult func validate(_ category: WebDAVBackupCategory, _ data: Data) async throws -> WebDAVRestoreContents
    /// 全部写入；任何一步失败都要回滚已写入的分类再抛出。
    func apply(_ staged: [(WebDAVBackupCategory, Data)], confirmedLegacyEPUBs: Bool) async throws
    func availableBytes() throws -> Int64
}

struct WebDAVProductionLocalData: WebDAVBackupLocalData {
    let rss: RSSStore
    let bookStore: BookStore?
    var documentsDirectory: URL = StorageLocations.documents
    /// 测试用：把文件分类指向隔离目录，并跳过对全局 store 的重载。生产为空。
    var fileOverrides: [WebDAVBackupCategory: URL] = [:]
    var recoveryDirectory: URL = WebDAVRestoreJournal.defaultDirectory
    #if DEBUG
    /// 测试暂停在真实分类写入之后；生产恢复顺序和文件内容不变。
    var afterCategoryWrite: (@Sendable (WebDAVBackupCategory) async throws -> Void)?
    /// 验证owner发布前失败时，整个文件事务仍回滚且不清除active journal。
    var beforeStoreReload: (@Sendable () async throws -> Void)?
    #endif

    private static var replaceRulesFile: URL {
        FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0].appendingPathComponent("replace_rules.json")
    }
    private func file(_ category: WebDAVBackupCategory) -> URL? {
        if let url = fileOverrides[category] { return url }
        switch category {
        case .bookSources: return StorageLocations.bookSourcesFile
        case .bookshelf: return StorageLocations.booksMetadataFile
        case .replaceRules: return Self.replaceRulesFile
        case .rss: return nil
        }
    }

    func export(_ category: WebDAVBackupCategory) async throws -> Data? {
        if category == .bookSources, fileOverrides.isEmpty {
            let sources = await MainActor.run { BookSourceStore.shared }
            await sources.waitUntilLoaded()
            await sources.queuedWritesLanded()
        }
        switch category {
        case .rss:
            return try await rss.backupData()
        case .bookshelf:
            await BookStore.queuedWritesLanded()
            guard let url = file(category), FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try await exportShelf(url)
        case .bookSources, .replaceRules:
            guard let url = file(category), FileManager.default.fileExists(atPath: url.path) else { return nil }
            return try Data(contentsOf: url)
        }
    }

    @discardableResult @concurrent
    func validate(_ category: WebDAVBackupCategory, _ data: Data) async throws -> WebDAVRestoreContents {
        try Task.checkCancellation()
        let started = SourcePerfTrace.now
        let onMain = { Thread.isMainThread }()
        defer {
            SourcePerfTrace.record("webdav.restore.validate", "main=\(onMain) category=\(category.rawValue) bytes=\(data.count)",
                since: started, mainThreadStallBreadcrumb: false)
        }
        let contents: WebDAVRestoreContents
        do {
            let decoder = JSONDecoder()
            switch category {
            case .bookSources: contents = .bookSources(try decoder.decode([BookSource].self, from: data).count)
            case .bookshelf:
                let books = try decoder.decode([ReadingBook].self, from: data)
                guard Set(books.map(\.id)).count == books.count else { throw WebDAVBackupError.corrupt(category) }
                var unverified = [WebDAVRestoreContents.UnverifiedEPUB]()
                for book in books {
                    if let digest = book.epubAssetSHA256 {
                        guard FolderSyncLibraryAdapter.isLocalEPUB(book), digest.utf8.count == 64,
                              digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                            throw WebDAVBackupError.corrupt(category)
                        }
                    } else if FolderSyncLibraryAdapter.isLocalEPUB(book) {
                        unverified.append(.init(id: book.id, title: book.title))
                    }
                }
                contents = unverified.isEmpty ? .books(books.count) : .booksWithUnverifiedEPUBs(books.count, unverified)
            case .replaceRules: contents = .rules(try decoder.decode([ReplaceRule].self, from: data).count)
            case .rss:
                let snapshot = try await RSSBackupCodec.decode(data)
                contents = .rss(sources: snapshot.sources.count, states: snapshot.statuses.count)
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            try Task.checkCancellation()
            throw WebDAVBackupError.corrupt(category)
        }
        try Task.checkCancellation()
        return contents
    }

    private struct PendingRestore {
        let journal: WebDAVRestoreJournal
        let token: WebDAVRestoreJournal.Token
        let targets: [WebDAVRestoreJournal.Role: URL]
        let restoresRSS: Bool
    }

    @concurrent
    private func exportShelf(_ file: URL) async throws -> Data {
        let started = SourcePerfTrace.now
        let onMain = { Thread.isMainThread }()
        var books = try WebDAVManager.bookshelfBackupRecords(from: Data(contentsOf: file))
        defer {
            SourcePerfTrace.record("webdav.backup.shelf", "main=\(onMain) books=\(books.count)",
                                   since: started, mainThreadStallBreadcrumb: false)
        }
        for index in books.indices where FolderSyncLibraryAdapter.isLocalEPUB(books[index]) {
            try Task.checkCancellation()
            let url = documentsDirectory.appendingPathComponent(books[index].contentFilename)
            if let digest = try await FolderSyncLibraryAdapter.epubDigestIfPresent(url) {
                if let known = books[index].epubAssetSHA256, known != digest { throw WebDAVBackupError.epubMismatch }
                books[index].epubAssetSHA256 = digest
            }
        }
        return try JSONEncoder().encode(books)
    }

    private struct ShelfBindings: Sendable {
        let revision: UInt64?
        var files: [(url: URL, digest: String?)] = []
    }

    // 在开启恢复日志前确定本机路径。日志、磁盘和 BookStore 必须使用同一份已核对的书架。
    @concurrent
    private func bindShelf(_ data: Data, confirmedLegacyEPUBs: Bool) async throws -> (Data, ShelfBindings) {
        let started = SourcePerfTrace.now
        let onMain = { Thread.isMainThread }()
        defer {
            SourcePerfTrace.record("webdav.restore.bindShelf", "main=\(onMain) bytes=\(data.count)",
                                   since: started, mainThreadStallBreadcrumb: false)
        }
        var books = try JSONDecoder().decode([ReadingBook].self, from: data)
        let (revision, records) = await MainActor.run { (bookStore?.mutationRevision, bookStore?.readingBooks ?? []) }
        var bindings = ShelfBindings(revision: revision)
        var local = [UUID: ReadingBook]()
        var owners = [String: Set<UUID>]()
        for book in records {
            local[book.id] = book
            if !book.contentFilename.isEmpty { owners[book.contentFilename.lowercased(), default: []].insert(book.id) }
        }
        var changed = false
        for i in books.indices where FolderSyncLibraryAdapter.isLocalEPUB(books[i]) {
            try Task.checkCancellation()
            let remote = books[i]
            if remote.epubAssetSHA256 == nil && !confirmedLegacyEPUBs { throw WebDAVBackupError.epubUnconfirmed }
            let existing = local[remote.id]
            if let existing, !FolderSyncLibraryAdapter.isLocalEPUB(existing) { throw WebDAVBackupError.epubMismatch }
            let filename = existing?.contentFilename ?? remote.contentFilename
            let key = filename.lowercased()
            owners[key, default: []].insert(remote.id)
            guard owners[key]?.count == 1 else { throw WebDAVBackupError.epubMismatch }
            let url = documentsDirectory.appendingPathComponent(filename)
            let actual = try await FolderSyncLibraryAdapter.epubDigestIfPresent(url)
            let identities = Set([remote.epubAssetSHA256, existing?.epubAssetSHA256, actual].compactMap { $0 })
            guard identities.count <= 1 else { throw WebDAVBackupError.epubMismatch }
            bindings.files.append((url, actual))
            if filename != remote.contentFilename || remote.epubAssetSHA256 != identities.first {
                books[i].contentFilename = filename
                books[i].epubAssetSHA256 = identities.first
                changed = true
            }
        }
        guard await bookStore?.mutationRevision == revision else { throw WebDAVBackupError.previewExpired }
        return (changed ? try JSONEncoder().encode(books) : data, bindings)
    }

    func apply(_ input: [(WebDAVBackupCategory, Data)], confirmedLegacyEPUBs: Bool = false) async throws {
        var resolved = input
        var checked: ShelfBindings?
        if let index = input.firstIndex(where: { $0.0 == .bookshelf }) {
            try await validate(.bookshelf, input[index].1)
            let (data, bindings) = try await bindShelf(input[index].1, confirmedLegacyEPUBs: confirmedLegacyEPUBs)
            resolved[index].1 = data
            checked = bindings
        }
        let staged = resolved
        let bindings = checked
        if staged.contains(where: { $0.0 == .rss }) {
            try await rss.withRestoreTransaction { previous, transaction in
                let pending = try await apply(staged, previousRSS: previous, transaction: transaction)
                try await finish(pending, staged: staged, previousRSS: previous, bindings: bindings)
            }
        } else {
            let pending = try await apply(staged, previousRSS: nil, transaction: nil)
            try await finish(pending, staged: staged, previousRSS: nil, bindings: bindings)
        }
    }

    private func finish(_ pending: PendingRestore, staged: [(WebDAVBackupCategory, Data)],
                        previousRSS: RSSStore.RestoreState?, bindings: ShelfBindings?) async throws {
        do {
            #if DEBUG
            try await beforeStoreReload?()
            #endif
            if let bindings {
                for file in bindings.files {
                    guard try await FolderSyncLibraryAdapter.epubDigestIfPresent(file.url) == file.digest else {
                        throw WebDAVBackupError.epubMismatch
                    }
                }
            }
            try Task.checkCancellation()
            try await reload(staged, expectedRevision: bindings?.revision)
            try await pending.journal.commit(pending.token)
        } catch {
            let originalError = error
            var rollbackFailed = false
            if pending.restoresRSS, let previousRSS {
                do { try await rss.restoreLocalState(previousRSS) }
                catch {
                    rollbackFailed = true
                    AppLogger.sync("WebDAV RSS owner rollback failed; local copies retained", level: .fault)
                }
            }
            do { try await pending.journal.recover(targets: pending.targets, token: pending.token) }
            catch {
                rollbackFailed = true
                AppLogger.sync("WebDAV file rollback failed; journal retained", level: .fault)
            }
            if rollbackFailed { throw WebDAVBackupError.rollbackFailed }
            throw originalError
        }
    }

    private func apply(_ staged: [(WebDAVBackupCategory, Data)], previousRSS: RSSStore.RestoreState?,
                       transaction: UUID?) async throws -> PendingRestore {
        let started = SourcePerfTrace.now
        let onMain = { Thread.isMainThread }()
        defer {
            SourcePerfTrace.record("webdav.restore.apply", "main=\(onMain) categories=\(staged.count) bytes=\(staged.reduce(0) { $0 + $1.1.count })",
                since: started, mainThreadStallBreadcrumb: false)
        }
        guard !staged.isEmpty, Set(staged.map(\.0)).count == staged.count else { throw WebDAVBackupError.corrupt(nil) }
        for (category, data) in staged { try await validate(category, data) }
        if fileOverrides.isEmpty {
            await BookStore.queuedWritesLanded()
            if staged.contains(where: { $0.0 == .bookSources }) {
                let sources = await MainActor.run { BookSourceStore.shared }
                await sources.waitUntilLoaded()
                await sources.queuedWritesLanded()
            }
        }
        let files = staged.filter { $0.0 != .rss }
        let rssData = staged.first { $0.0 == .rss }?.1
        var targets: [WebDAVRestoreJournal.Role: URL] = [:]
        for (category, _) in files {
            guard let role = category.restoreRole, let url = file(category) else { throw WebDAVBackupError.corrupt(category) }
            targets[role] = url
        }
        if rssData != nil { targets.merge(await rss.restoreFileTargets) { _, new in new } }
        let oldBytes = try targets.values.reduce(Int64(0)) { bytes, url in
            guard FileManager.default.fileExists(atPath: url.path) else { return bytes }
            return bytes + ((try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0)
        }
        let newBytes = staged.reduce(Int64(0)) { $0 + Int64($1.1.count) }
        // RSS owner自己的副本、journal原副本和原子替换临时文件都计入空间预算。
        guard try availableBytes() >= oldBytes * 3 + newBytes * 2 + 16 * 1_024 * 1_024 else {
            throw WebDAVBackupError.insufficientSpace
        }
        let journal = fileOverrides.isEmpty && recoveryDirectory == WebDAVRestoreJournal.defaultDirectory
            ? WebDAVRestoreJournal.shared : WebDAVRestoreJournal(directory: recoveryDirectory)
        let token = try await journal.begin(targets: targets)
        var rssStarted = false
        do {
            for (category, data) in files {
                guard let url = file(category) else { throw WebDAVBackupError.corrupt(category) }
                try Task.checkCancellation()
                try data.write(to: url, options: .atomic)
                #if DEBUG
                try await afterCategoryWrite?(category)
                #endif
            }
            // RSSStore自行持有包含正文/变量的原状态，并在落盘异常时回滚。
            if let rssData, let transaction {
                rssStarted = true
                try await rss.restoreBackup(rssData, transaction: transaction)
                #if DEBUG
                try await afterCategoryWrite?(.rss)
                #endif
            }
            return PendingRestore(journal: journal, token: token, targets: targets, restoresRSS: rssData != nil)
        } catch {
            let originalError = error
            var rollbackFailed = false
            if rssStarted, let previousRSS {
                do { try await rss.restoreLocalState(previousRSS) }
                catch {
                    rollbackFailed = true
                    AppLogger.sync("WebDAV RSS owner rollback failed; local copies retained", level: .fault)
                }
            }
            do { try await journal.recover(targets: targets, token: token) }
            catch {
                rollbackFailed = true
                AppLogger.sync("WebDAV file rollback failed; journal retained", level: .fault)
            }
            if rollbackFailed { throw WebDAVBackupError.rollbackFailed }
            throw originalError
        }
    }

    private func reload(_ staged: [(WebDAVBackupCategory, Data)], expectedRevision: UInt64?) async throws {
        let sourceData = fileOverrides.isEmpty ? staged.first { $0.0 == .bookSources }?.1 : nil
        let ruleData = fileOverrides.isEmpty ? staged.first { $0.0 == .replaceRules }?.1 : nil
        let shelfData = staged.first { $0.0 == .bookshelf }?.1

        let sourceStore = sourceData == nil ? nil : await MainActor.run { BookSourceStore.shared }
        let expectedSourceRevision = sourceStore?.mutationRevision
        let preparedSources: [BookSource]?
        if let sourceData {
            preparedSources = try await Task.detached(priority: .utility) { try Self.prepareSources(data: sourceData) }.value
        } else { preparedSources = nil }

        let ruleStore = ruleData == nil ? nil : await MainActor.run { ReplaceRuleStore.shared }
        let expectedRuleRevision: Int?
        if let ruleStore { expectedRuleRevision = await MainActor.run { ruleStore.revision } }
        else { expectedRuleRevision = nil }
        let preparedRules: [ReplaceRule]?
        if let ruleData {
            preparedRules = try await Task.detached(priority: .utility) { try Self.prepareRules(data: ruleData) }.value
        } else { preparedRules = nil }

        let preparedShelf: BookStore.RestoredShelfSnapshot?
        if let shelfData, let bookStore { preparedShelf = try await bookStore.prepareRestoredShelf(shelfData) }
        else { preparedShelf = nil }

        // Nothing is published until every decode/merge is complete and every store still has
        // the revision captured before preparation. The synchronous MainActor section has no
        // suspension point, so edits cannot be overwritten between check and publication.
        try await MainActor.run {
            if let sourceStore, let expectedSourceRevision,
               sourceStore.mutationRevision != expectedSourceRevision { throw RSSImportService.Issue.stalePlan }
            if let ruleStore, let expectedRuleRevision,
               ruleStore.revision != expectedRuleRevision { throw RSSImportService.Issue.stalePlan }
            if let bookStore, let preparedShelf {
                guard bookStore.mutationRevision == expectedRevision else { throw WebDAVBackupError.previewExpired }
                try bookStore.applyRestoredShelf(preparedShelf)
            }
            if let sourceStore, let preparedSources, let expectedSourceRevision,
               !sourceStore.applyRestoredSources(preparedSources, expectedMutationRevision: expectedSourceRevision) {
                throw RSSImportService.Issue.stalePlan
            }
            if let ruleStore, let preparedRules, let expectedRuleRevision,
               !ruleStore.applyRestoredRules(preparedRules, expectedRevision: expectedRuleRevision) {
                throw RSSImportService.Issue.stalePlan
            }
        }
    }

    private nonisolated static func prepareSources(data: Data) throws -> [BookSource] {
        try SourcePerfTrace.span("webdav.reload.sources", "main=\(Thread.isMainThread) bytes=\(data.count)", thresholdMs: 0) {
            let incoming = try JSONDecoder().decode([BookSource].self, from: data)
            let deduped = BookSourceStore.dedupedByURL(incoming)
            guard Set(deduped.map(\.id)).count == deduped.count else { throw WebDAVBackupError.corrupt(.bookSources) }
            return deduped
        }
    }

    private nonisolated static func prepareRules(data: Data) throws -> [ReplaceRule] {
        try SourcePerfTrace.span("webdav.reload.rules", "main=\(Thread.isMainThread) bytes=\(data.count)", thresholdMs: 0) {
            let incoming = try JSONDecoder().decode([ReplaceRule].self, from: data)
            return ReplaceRuleStore.deduplicated(incoming)
        }
    }

    func availableBytes() throws -> Int64 {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let values = try home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        return values.volumeAvailableCapacityForImportantUsage ?? 0
    }
}

extension WebDAVManager {
    /// 上传一个新版本。manifest 最后写入；中途失败或取消时，远端只留下不会被列出的残缺目录。
    nonisolated func backupVersion(categories: Set<WebDAVBackupCategory>, local: any WebDAVBackupLocalData,
                                   now: Date = Date()) async throws -> WebDAVBackupManifest {
        guard !categories.isEmpty else { throw WebDAVBackupError.nothingSelected }
        var payloads: [(WebDAVBackupCategory, Data)] = []
        for category in WebDAVBackupCategory.allCases where categories.contains(category) {
            try Task.checkCancellation()
            guard let data = try await local.export(category) else { continue }
            guard data.count <= WebDAVBackupLayout.maximumFileBytes else { throw WebDAVBackupError.tooLarge }
            payloads.append((category, data))
        }
        guard !payloads.isEmpty else { throw WebDAVBackupError.nothingToBackUp }
        let name = WebDAVBackupLayout.name(date: now, deviceID: Self.backupDeviceID)
        let directory = try WebDAVBackupLayout.directory(name)
        try await mkcol(path: "/readerfork-dev/")
        try await mkcol(path: WebDAVBackupLayout.root)
        try await mkcol(path: directory, requireNew: true)
        for (category, data) in payloads {
            try Task.checkCancellation()
            try await put(data: data, path: directory + category.fileName)
        }
        try Task.checkCancellation()
        let (deviceName, version) = await MainActor.run {
            (UIDevice.current.name, Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
        }
        let manifest = WebDAVBackupManifest(format: WebDAVBackupManifest.currentFormat, name: name, created: now,
            deviceName: deviceName, appVersion: version,
            files: payloads.map { .init(category: $0.0, size: $0.1.count, sha256: WebDAVBackupLayout.digest($0.1)) })
        try await put(data: try WebDAVBackupLayout.encodeManifest(manifest), path: directory + "manifest.json")
        await MainActor.run { self.lastSyncDate = now }
        return manifest
    }

    /// 已提交（有可解析 manifest）的版本，新到旧，最多最近 50 个。没有备份目录时返回空。
    /// 缺 manifest（上传中断）或 manifest 损坏的目录跳过；认证/网络错误照常抛出，不当成“没有备份”。
    nonisolated func listBackupVersions() async throws -> [WebDAVBackupManifest] {
        let names: [String]
        do { names = try WebDAVBackupLayout.names(fromListing: await propfindListing(path: WebDAVBackupLayout.root)) }
        catch WebDAVError.fileNotFound { return [] }
        var result: [WebDAVBackupManifest] = []
        for name in names.prefix(50) {
            try Task.checkCancellation()
            do { result.append(try await backupManifest(name)) }
            catch WebDAVError.fileNotFound { continue }
            catch let error as WebDAVBackupError {
                AppLogger.sync("WebDAV backup version skipped: \(error)", level: .notice)
                continue
            }
        }
        return result
    }

    nonisolated func backupManifest(_ name: String, restoreConnection: UInt64? = nil) async throws -> WebDAVBackupManifest {
        let data = try await get(path: try WebDAVBackupLayout.directory(name) + "manifest.json", maximumBytes: 65_536,
                                 restoreConnection: restoreConnection)
        return try WebDAVBackupLayout.decodeManifest(data, expectedName: name)
    }

    /// 只下载所选分类，校验大小、SHA-256 与内容格式；不创建恢复日志，不改本机库。
    @concurrent nonisolated func prepareRestore(_ name: String, categories: Set<WebDAVBackupCategory>,
                                                local: any WebDAVBackupLocalData,
                                                matching expectedManifest: WebDAVBackupManifest? = nil) async throws -> WebDAVPreparedRestore {
        try Task.checkCancellation()
        guard !categories.isEmpty else { throw WebDAVBackupError.nothingSelected }
        let connection = await connectionRevision
        let manifest = try await backupManifest(name, restoreConnection: connection)
        // 比较 format 1 实际保存的完整清单：ISO 8601 写入时不保留小数秒。
        if let expectedManifest,
           try WebDAVBackupLayout.encodeManifest(expectedManifest) != WebDAVBackupLayout.encodeManifest(manifest) {
            throw WebDAVBackupError.previewExpired
        }
        let entries = manifest.files.filter { categories.contains($0.category) }
        guard !entries.isEmpty else { throw WebDAVBackupError.nothingToBackUp }
        guard entries.count == categories.count else { throw WebDAVBackupError.previewExpired }
        guard entries.reduce(0, { $0 + $1.size }) <= WebDAVBackupLayout.maximumPreviewBytes else {
            throw WebDAVBackupError.previewTooLarge
        }
        let directory = try WebDAVBackupLayout.directory(name)
        var staged: [(WebDAVBackupCategory, Data)] = []
        var contents: [WebDAVBackupCategory: WebDAVRestoreContents] = [:]
        for entry in entries {
            try Task.checkCancellation()
            let data: Data
            do {
                data = try await get(path: directory + entry.category.fileName, maximumBytes: max(1, entry.size),
                                     restoreConnection: connection)
            } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
                throw WebDAVBackupError.corrupt(entry.category)
            }
            guard data.count == entry.size, WebDAVBackupLayout.digest(data) == entry.sha256 else {
                throw WebDAVBackupError.corrupt(entry.category)
            }
            contents[entry.category] = try await local.validate(entry.category, data)
            staged.append((entry.category, data))
        }
        try await checkRestoreConnection(connection)
        return await WebDAVPreparedRestore(contents: contents, version: name, categories: categories,
            connection: connection, owner: self, payload: .init(staged: staged, local: local))
    }

    @discardableResult
    @concurrent nonisolated func applyPreparedRestore(_ prepared: WebDAVPreparedRestore, version: String,
                                                      categories: Set<WebDAVBackupCategory>,
                                                      confirmedLegacyEPUBs: Bool = false) async throws -> [WebDAVBackupCategory] {
        let payload = try await prepared.take(self, version: version, categories: categories)
        let staged = payload.staged
        let needed = Int64(staged.reduce(0) { $0 + $1.1.count }) * 2 + 16 * 1_024 * 1_024
        guard try payload.local.availableBytes() >= needed else { throw WebDAVBackupError.insufficientSpace }
        // 走唯一的本机恢复事务；确认后不再向远端请求或切换至其他快照。
        try await checkRestoreConnection(prepared.connection)
        try Task.checkCancellation()
        try await payload.local.apply(staged, confirmedLegacyEPUBs: confirmedLegacyEPUBs)
        await MainActor.run { self.lastSyncDate = Date() }
        return staged.map(\.0)
    }

    @discardableResult
    nonisolated func restoreVersion(_ name: String, categories: Set<WebDAVBackupCategory>,
                                    local: any WebDAVBackupLocalData) async throws -> [WebDAVBackupCategory] {
        let prepared = try await prepareRestore(name, categories: categories, local: local)
        return try await applyPreparedRestore(prepared, version: name, categories: categories)
    }
}
