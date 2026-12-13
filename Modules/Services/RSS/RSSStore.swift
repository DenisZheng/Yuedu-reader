import Foundation
import Combine
import SwiftUI

@MainActor
final class RSSStore: ObservableObject {
    static let shared = RSSStore(storageDirectory: defaultStorageDirectory, loadInBackground: true)
    private static var defaultStorageDirectory: URL {
        #if DEBUG
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-rss-store-dir"), arguments.indices.contains(index + 1) {
            return URL(fileURLWithPath: arguments[index + 1], isDirectory: true)
        }
        #endif
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!
    }

    @Published var sources: [RSSSource] = [] { didSet {
        configurationRevision &+= 1
        if let sourceMutationIDs {
            for id in sourceMutationIDs {
                sourceRuntimeRevisions[id] = configurationRevision
                invalidateRuntimes(for: id)
            }
        } else {
            // 外部整库替换/恢复没有逐源变更合同，继续保守撤销全部请求，不丢失安全闸门。
            globalRuntimeRevision = configurationRevision
            invalidateRuntimes()
        }
    } }
    @Published var folders: [RSSFolder] = [] { didSet { configurationRevision &+= 1 } }
    private(set) var configurationRevision: UInt64 = 0
    private var globalRuntimeRevision: UInt64 = 0
    private var sourceRuntimeRevisions: [String: UInt64] = [:]
    private var sourceMutationIDs: Set<String>?

    /// owner已知的配置修改只撤销相关源；空集合表示不影响请求合同的发现地址/本地排序。
    private func mutateSources(invalidating ids: Set<String>, _ mutation: () -> Void) {
        let previous = sourceMutationIDs
        sourceMutationIDs = ids
        defer { sourceMutationIDs = previous }
        mutation()
    }

    func runtimeRevision(for sourceID: String) -> UInt64 {
        max(globalRuntimeRevision, sourceRuntimeRevisions[sourceID, default: 0])
    }
    func authenticationRevision(for sourceID: String) -> UInt64 {
        authenticationRevisions[sourceID, default: 0]
    }
    private var authenticationRevisions: [String: UInt64] = [:]
    private var sourceVariables: [String: [String: String]] = [:]
    private var sourceOptionJSON: [String: String] = [:]
    let runtimeIdentity = UUID().uuidString
    private final class RuntimeReference {
        weak var value: RSSRuntimeState?
        init(_ value: RSSRuntimeState) { self.value = value }
    }
    // 生命周期登记，不是缓存。弱引用也能使被共享LRU淘汰但仍在请求中的会话失效。
    private var runtimes: [String: [RuntimeReference]] = [:]

    func registerRuntime(_ value: RSSRuntimeState, source: RSSSource, ticket: RSSRequestTicket) -> Bool {
        guard accepts(ticket), let current = self.source(id: source.id), current.matchesRuntimeContract(of: source) else { return false }
        var entries = (runtimes[source.id] ?? []).filter { $0.value != nil }
        if !entries.contains(where: { $0.value === value }) { entries.append(RuntimeReference(value)) }
        runtimes[source.id] = entries
        return true
    }

    private func invalidateRuntimes(for sourceID: String? = nil) {
        let keys = sourceID.map { [$0] } ?? Array(runtimes.keys)
        for key in keys {
            for entry in runtimes.removeValue(forKey: key) ?? [] { entry.value?.invalidate() }
        }
    }
    @Published private var cachedArticlesBySource: [String: [RSSArticleRecord]] = [:] { didSet { contentRevision &+= 1 } }
    @Published private var articleStatuses: [String: RSSArticleStatus] = [:] { didSet { contentRevision &+= 1 } }
    /// 隐私模式下远程搜索产生的条目 ID：仅限内存会话，即使退出隐私模式也绝不落盘，也不写入搜索词到状态文件。
    private var ephemeralSearchArticleIDs: Set<String> = []
    var sourceBrowseRevision: UInt64 { configurationRevision &+ contentRevision }
    var isPrivacyModeActive: Bool { privacyStore.isPrivacyModeActive }
    private var contentRevision: UInt64 = 0
    // 仅owner派生索引：避免状态动作逐次扫描全库；不持有另一份内容/状态。
    private var articleIndex = ArticleIndex()
    @Published private var feedMetadataBySource: [String: RSSFeedFetchMetadata] = [:]

    private let storageDirectory: URL
    private let privacyStore: PrivacySettingsStore
    private var startup: Task<Void, Never>?

    init(storageDirectory: URL = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first!,
         loadInBackground: Bool = false,
         privacyStore: PrivacySettingsStore = .shared) {
        self.storageDirectory = storageDirectory
        self.privacyStore = privacyStore
        if loadInBackground {
            startup = Task {
                let snapshot = await Self.readOnLaunch(storageDirectory)
                apply(snapshot)
                startup = nil
            }
        } else {
            apply(Self.readStorage(storageDirectory))
        }
    }

    /// 首屏、通知和后台刷新等待同一个任务，不会各自读盘或重复发布。
    func waitUntilLoaded() async {
        await startup?.value
    }

    func addSource(_ source: RSSSource) {
        if let groupName = normalizedFolderName(source.sourceGroup) {
            ensureFolderExists(named: groupName)
        }
        mutateSources(invalidating: [source.id]) { sources.append(source) }
        save([.sources, .folders])
    }

    func addSources(_ newSources: [RSSSource]) -> Int {
        addSourcesReturningAdded(newSources).count
    }

    func addSourcesReturningAdded(_ newSources: [RSSSource]) -> [RSSSource] {
        guard !newSources.isEmpty else { return [] }
        let changes = importSnapshot().adding(newSources)
        guard changes.added > 0 else { return [] }
        mutateSources(invalidating: changes.changedIDs) { sources = changes.sources }
        if changes.folders.count != folders.count {
            folders = changes.folders
            save([.sources, .folders])
        } else {
            save(.sources)
        }
        return Array(sources.suffix(changes.added))
    }

    func importOPML(_ input: RSSOPMLParser.Input) async throws -> Set<String> {
        let imported = try await RSSOPMLParser.sources(from: input)
        let changes = try await RSSOPMLParser.prepare(imported, snapshot: importSnapshot())
        try await commitImport(changes)
        return changes.changedIDs
    }

    func removeSource(at offsets: IndexSet) {
        let ids = offsets.compactMap { index -> String? in
            guard sources.indices.contains(index) else { return nil }
            return sources[index].id
        }
        removeSources(ids: ids)
    }

    func removeSources(ids: [String]) {
        guard !ids.isEmpty else { return }
        let sourceIDs = Set(ids)
        let articleIDs = Set(sourceIDs.flatMap { cachedArticlesBySource[$0]?.map(\.id) ?? [] })
        let legacyIDs = Set(sourceIDs.flatMap { cachedArticlesBySource[$0]?.compactMap(\.legacyID) ?? [] })

        mutateSources(invalidating: sourceIDs) { sources.removeAll { sourceIDs.contains($0.id) } }
        for sourceID in sourceIDs {
            indexArticles([], replacing: cachedArticlesBySource[sourceID] ?? [], for: sourceID)
            cachedArticlesBySource[sourceID] = nil
            feedMetadataBySource[sourceID] = nil
            sourceVariables[sourceID] = nil
            sourceOptionJSON[sourceID] = nil
            authenticationRevisions[sourceID, default: 0] &+= 1
        }
        articleStatuses = articleStatuses.filter { key, value in
            !articleIDs.contains(key) && !sourceIDs.contains(value.sourceID ?? "")
                && !(legacyIDs.contains(key) && articleIndex.legacyIDs[key] == nil)
        }
        privacyStore.setRSSSourcePrivate(false, sourceIDs: ids)
        save()
    }

    func updateSource(_ source: RSSSource) {
        if let index = sources.firstIndex(where: { $0.id == source.id }) {
            var normalized = source
            normalized.sourceGroup = normalizedFolderName(source.sourceGroup)
            if let groupName = normalized.sourceGroup {
                ensureFolderExists(named: groupName)
            }
            guard sources[index] != normalized else { return }
            clearFeedMetadata(for: source.id)
            mutateSources(invalidating: [source.id]) { sources[index] = normalized }
            save([.sources, .folders])
        }
    }

    func applyResolvedFeedURL(_ feedURL: String?, homepageURL: String?, to sourceID: String) {
        guard let index = sources.firstIndex(where: { $0.id == sourceID }) else { return }

        var source = sources[index]
        var didChange = false

        if let feedURL,
           !feedURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           source.resolvedFeedURL != feedURL {
            source.resolvedFeedURL = feedURL
            didChange = true
        }

        if let homepageURL,
           !homepageURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           source.homepageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            source.homepageURL = homepageURL
            didChange = true
        }

        if didChange {
            mutateSources(invalidating: []) { sources[index] = source }
            saveRefreshResult(.sources)
        }
    }

    func setArticleSortOrder(_ order: RSSArticleSortOrder, for sourceID: String) {
        guard let index = sources.firstIndex(where: { $0.id == sourceID }) else { return }
        guard sources[index].articleSortOrder != order else { return }
        mutateSources(invalidating: []) { sources[index].articleSortOrder = order }
        save([.sources])
    }

    func addFolder(named name: String) -> Bool {
        guard let name = normalizedFolderName(name),
              !folders.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return false
        }

        folders.append(RSSFolder(name: name, sortOrder: nextFolderSortOrder()))
        save()
        return true
    }

    func updateFolder(_ folder: RSSFolder) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }),
              let newName = normalizedFolderName(folder.name) else {
            return
        }

        let oldName = folders[index].name
        folders[index].name = newName
        privacyStore.renameRSSGroup(from: oldName, to: newName)
        for sourceIndex in sources.indices where sourceGroup(sources[sourceIndex].sourceGroup, matches: oldName) {
            let id = sources[sourceIndex].id
            mutateSources(invalidating: [id]) { sources[sourceIndex].sourceGroup = newName }
        }
        save()
    }

    func removeFolder(_ folder: RSSFolder, deleteSources: Bool = true) {
        guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { return }
        folders.remove(at: index)
        if deleteSources {
            let ids = sources.filter { sourceGroup($0.sourceGroup, matches: folder.name) }.map(\.id)
            if ids.isEmpty {
                save()
            } else {
                removeSources(ids: ids)
            }
        } else {
            for sourceIndex in sources.indices where sourceGroup(sources[sourceIndex].sourceGroup, matches: folder.name) {
                let id = sources[sourceIndex].id
                mutateSources(invalidating: [id]) { sources[sourceIndex].sourceGroup = nil }
            }
            save()
        }
    }

    func rootSources() -> [RSSSource] {
        sources(inFolderNamed: nil)
    }

    func sources(in folder: RSSFolder) -> [RSSSource] {
        sources(inFolderNamed: folder.name)
    }

    func moveSources(inFolderNamed folderName: String?, fromOffsets sourceOffsets: IndexSet, toOffset destination: Int) {
        var ordered = sources(inFolderNamed: normalizedFolderName(folderName))
        ordered.move(fromOffsets: sourceOffsets, toOffset: destination)

        for (sortOrder, source) in ordered.enumerated() {
            guard let index = sources.firstIndex(where: { $0.id == source.id }) else { continue }
            mutateSources(invalidating: []) { sources[index].sortOrder = sortOrder }
        }
        save()
    }

    func moveFolders(fromOffsets offsets: IndexSet, toOffset destination: Int) {
        var ordered = orderedFolders()
        ordered.move(fromOffsets: offsets, toOffset: destination)

        for (sortOrder, folder) in ordered.enumerated() {
            guard let index = folders.firstIndex(where: { $0.id == folder.id }) else { continue }
            folders[index].sortOrder = sortOrder
        }
        save()
    }

    func orderedFolders() -> [RSSFolder] {
        folders.sorted { lhs, rhs in
            if lhs.sortOrder == rhs.sortOrder {
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return lhs.sortOrder < rhs.sortOrder
        }
    }

    func nextSourceSortOrder(in folder: RSSFolder?) -> Int {
        nextSourceSortOrder(inFolderNamed: folder?.name)
    }

    @discardableResult
    func mergeFetchedItems(_ items: [RSSItem], for sourceID: String,
                           scope: RSSArticleScope = .feed, append: Bool = false,
                           privacyModeAtRequestStart: Bool = false) -> [RSSArticleRecord] {
        guard source(id: sourceID) != nil else { return [] }
        let scope = items.first?.scope ?? scope
        let items = items.map { $0.identified(sourceID: sourceID, scope: scope) }
        let existingRecords = cachedArticlesBySource[sourceID] ?? []

        // Real-world feeds (and Legado custom-rule sources whose uniqueID
        // falls back to link then title) routinely emit duplicate GUIDs, which
        // become duplicate RSSItem.id. A prior build persisted those duplicates
        // into cachedArticlesBySource, and the uniqueKeysWithValues initializer
        // traps on duplicate keys — Crashlytics 5dd3bb... (main-thread
        // assertionFailure inside _NativeDictionary.merge). Build the lookup
        // crash-safely so an already-corrupted cache self-heals on the next
        // refresh instead of taking the app down. This is an invariant guard
        // for cached article records (keyed by id must be unique); it is not a
        // retry/alternate path and stays even after the parser is hardened,
        // because feed GUIDs are external data we cannot trust to be unique.
        let existingByID = Dictionary(existingRecords.map { ($0.id, $0) },
                                      uniquingKeysWith: { first, _ in first })

        let hadExistingCache = !existingRecords.isEmpty
        let fetchedAt = Date()

        // Same root cause: dedupe incoming items by id (keep first occurrence /
        // feed order) so we never persist duplicate records in the first place.
        var seenIDs = Set<String>()
        let dedupedItems = items.filter { seenIDs.insert($0.id).inserted }

        var mergedRecords = dedupedItems.map { item in
            var record = RSSArticleRecord(item: item, fetchedAt: fetchedAt, status: articleStatuses[item.id])
            if let oldRecord = existingByID[item.id] {
                // First seen, not last fetched: re-stamping every record made every refresh
                // look like a change and rewrote the whole article file (below).
                record.fetchedAt = oldRecord.fetchedAt
                record.fullText = oldRecord.fullText
                record.fullTextHTML = oldRecord.fullTextHTML
                record.fullTextFetchedAt = oldRecord.fullTextFetchedAt
                record.fullTextIsPartial = oldRecord.fullTextIsPartial

                if articleStatuses[item.id] == nil {
                    record.isRead = oldRecord.isRead
                    record.isFavorite = oldRecord.isFavorite
                    record.lastOpenedAt = oldRecord.lastOpenedAt
                    record.readerScrollY = oldRecord.readerScrollY
                }
            }
            return record
        }
        // 刷新只替换当前分类/查询；缺席的收藏仍可从智能列表打开。
        mergedRecords += existingRecords.filter { record in
            !seenIDs.contains(record.id) && ((record.scope ?? .feed) != scope || append
                || (articleStatuses[record.id]?.isFavorite ?? record.isFavorite))
        }
        if append {
            // 下一页更新已存在条目但不把它搬到最前；追加的新条目保持响应顺序。
            let values = Dictionary(mergedRecords.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            var orderedIDs = Set<String>()
            mergedRecords = (existingRecords.map(\.id) + mergedRecords.map(\.id)).compactMap { id in
                orderedIDs.insert(id).inserted ? values[id] : nil
            }
        }
        let changedScope = mergedRecords.filter { ($0.scope ?? .feed) == scope }
        let previousScope = existingRecords.filter { ($0.scope ?? .feed) == scope }
        let isEphemeralSearch = scope.kind == .search
            && (privacyModeAtRequestStart || privacyStore.isPrivacyModeActive)
        if changedScope != previousScope {
            cachedArticlesBySource[sourceID] = mergedRecords
            indexArticles(mergedRecords, replacing: existingRecords, for: sourceID)
            if isEphemeralSearch {
                ephemeralSearchArticleIDs.formUnion(changedScope.map(\.id))
            } else {
                ephemeralSearchArticleIDs.subtract(changedScope.map(\.id))
                saveRefreshResult(.articles)
            }
        }
        guard hadExistingCache else { return [] }
        return mergedRecords.filter { record in
            existingByID[record.id] == nil && !record.isRead
        }
    }

    @discardableResult
    func applyFeedResponse(_ response: RSSFeedResponse, for sourceID: String,
                           scope: RSSArticleScope = .feed, append: Bool = false,
                           privacyModeAtRequestStart: Bool = false) -> [RSSArticleRecord] {
        guard source(id: sourceID) != nil else { return [] }
        switch response {
        case .notModified:
            guard scope == .feed else { return [] }
            var metadata = feedMetadataBySource[sourceID] ?? RSSFeedFetchMetadata()
            metadata.lastFetchedAt = Date()
            feedMetadataBySource[sourceID] = metadata
            saveRefreshResult(.feedMetadata)
            return []

        case .updated(let items, let metadata, let feedInfo):
            if scope == .feed {
                feedMetadataBySource[sourceID] = metadata
                saveRefreshResult(.feedMetadata)
                applyFeedInfo(feedInfo, to: sourceID)
            }
            return mergeFetchedItems(items, for: sourceID, scope: scope, append: append,
                                      privacyModeAtRequestStart: privacyModeAtRequestStart)
        }
    }

    /// 分类/查询列表以持久owner的源顺序展示；空作用域绝不回退为全源缓存。
    func articles(for sourceID: String, scope: RSSArticleScope) -> [RSSArticleRecord] {
        articles(for: sourceID, scope: scope, sortOrder: .sourceOrder)
    }

    /// 按源内排序方式返回当前作用域条目；无法确定发布日期的条目放在末尾并保持原始顺序。
    func articles(for sourceID: String, scope: RSSArticleScope, sortOrder: RSSArticleSortOrder) -> [RSSArticleRecord] {
        let base = (cachedArticlesBySource[sourceID] ?? []).enumerated().compactMap { index, record -> RSSArticleRecord? in
            guard (record.scope ?? .feed) == scope, articleIndex.locations[record.id]?.index == index else { return nil }
            return record.applying(status: articleStatuses[record.id])
        }
        guard sortOrder != .sourceOrder, base.count > 1 else { return base }
        let indexed = base.enumerated().map { (offset: $0.offset, record: $0.element) }
        return indexed.sorted { lhs, rhs in
            switch (lhs.record.pubDate, rhs.record.pubDate) {
            case let (l?, r?) where l != r:
                return sortOrder == .newestFirst ? l > r : l < r
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.offset < rhs.offset
            }
        }.map(\.record)
    }

    func articles(for sourceID: String) -> [RSSArticleRecord] {
        (cachedArticlesBySource[sourceID] ?? []).enumerated()
            .compactMap { index, record -> RSSArticleRecord? in
                guard articleIndex.locations[record.id]?.index == index else { return nil }
                return record.applying(status: articleStatuses[record.id])
            }
            .sorted { lhs, rhs in
                (lhs.pubDate ?? lhs.fetchedAt) > (rhs.pubDate ?? rhs.fetchedAt)
            }
    }

    struct Timeline: Sendable {
        let records: [RSSArticleRecord]
        let sources: [String: RSSSource]
        let unread: Int
    }

    /// 视图只保留当前版本的结果；排序期间不跨线程访问 store。
    private struct ArticleSnapshot: Sendable {
        let sources: [RSSSource]
        let cache: [String: [RSSArticleRecord]]
        let statuses: [String: RSSArticleStatus]
        let locations: [String: (sourceID: String, index: Int)]
        let privacy: PrivacySettingsStore.RSSPrivacySnapshot

        func ordered(for kind: RSSSmartFeedKind?) -> [RSSArticleRecord] {
            var records: [RSSArticleRecord] = []
            let calendar = Calendar.current
            for source in sources where !privacy.isPrivate(source) {
                for (index, record) in (cache[source.id] ?? []).enumerated() {
                    guard let location = locations[record.id], location.sourceID == source.id, location.index == index else { continue }
                    if record.scope?.kind == .search { continue }
                    let article = record.applying(status: statuses[record.id])
                    switch kind {
                    case .today: guard calendar.isDateInToday(article.pubDate ?? article.fetchedAt) else { continue }
                    case .allUnread: guard !article.isRead else { continue }
                    case .starred: guard article.isFavorite else { continue }
                    case nil: break
                    }
                    records.append(article)
                }
            }
            records.sort { ($0.pubDate ?? $0.fetchedAt) > ($1.pubDate ?? $1.fetchedAt) }
            return records
        }

        @concurrent
        func scopedArticles(sourceID: String, scope: RSSArticleScope) async -> [RSSArticleRecord] {
            let records = cache[sourceID] ?? []
            return SourcePerfTrace.span("rss.feed.scope", "main=\(Thread.isMainThread) articles=\(records.count)") {
                var scoped: [RSSArticleRecord] = []
                scoped.reserveCapacity(records.count)
                for (index, record) in records.enumerated() {
                    if Task.isCancelled { return [] }
                    guard (record.scope ?? .feed) == scope,
                          let location = locations[record.id], location.sourceID == sourceID,
                          location.index == index else { continue }
                    scoped.append(record.applying(status: statuses[record.id]))
                }
                return scoped
            }
        }

        @concurrent
        func hasArticles(sourceID: String, scope: RSSArticleScope) async -> Bool {
            let records = cache[sourceID] ?? []
            return SourcePerfTrace.span("rss.feed.scope-exists", "main=\(Thread.isMainThread) articles=\(records.count)") {
                for (index, record) in records.enumerated() {
                    if Task.isCancelled { return false }
                    guard (record.scope ?? .feed) == scope,
                          let location = locations[record.id], location.sourceID == sourceID,
                          location.index == index else { continue }
                    return true
                }
                return false
            }
        }

        @concurrent
        func timeline(for kind: RSSSmartFeedKind) async -> Timeline {
            SourcePerfTrace.span("rss.timeline", "main=\(Thread.isMainThread) sources=\(sources.count)") {
                let records = ordered(for: kind)
                let index = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                return Timeline(records: records, sources: index, unread: records.lazy.filter { !$0.isRead }.count)
            }
        }
    }

    private func makeArticleSnapshot(privacy: PrivacySettingsStore.RSSPrivacySnapshot) -> ArticleSnapshot {
        .init(sources: sources, cache: cachedArticlesBySource, statuses: articleStatuses,
              locations: articleIndex.locations, privacy: privacy)
    }

    func scopedArticles(for sourceID: String, scope: RSSArticleScope) async -> [RSSArticleRecord] {
        await makeArticleSnapshot(privacy: privacyStore.rssPrivacySnapshot)
            .scopedArticles(sourceID: sourceID, scope: scope)
    }

    func hasArticles(for sourceID: String, scope: RSSArticleScope) async -> Bool {
        await makeArticleSnapshot(privacy: privacyStore.rssPrivacySnapshot)
            .hasArticles(sourceID: sourceID, scope: scope)
    }

    func timeline(for kind: RSSSmartFeedKind,
                  privacy: PrivacySettingsStore.RSSPrivacySnapshot? = nil) async -> Timeline {
        let effective = privacy ?? privacyStore.rssPrivacySnapshot
        return await makeArticleSnapshot(privacy: effective).timeline(for: kind)
    }

    func articles(for smartFeed: RSSSmartFeedKind,
                  privacy: PrivacySettingsStore.RSSPrivacySnapshot? = nil) -> [RSSArticleRecord] {
        let effective = privacy ?? privacyStore.rssPrivacySnapshot
        return makeArticleSnapshot(privacy: effective).ordered(for: smartFeed)
    }

    func allArticles(privacy: PrivacySettingsStore.RSSPrivacySnapshot? = nil) -> [RSSArticleRecord] {
        let effective = privacy ?? privacyStore.rssPrivacySnapshot
        return makeArticleSnapshot(privacy: effective).ordered(for: nil)
    }


    func status(for articleID: String) -> RSSArticleStatus? {
        if let status = articleStatuses[articleID], status.identityVersion == RSSIdentity.version { return status }
        guard let article = article(id: articleID) else { return nil }
        if let status = articleStatuses[article.id] { return status }
        // 早期Fork已经将状态镜像到各源记录；只继承该记录快照，不把歧义raw GUID广播到别的源。
        return RSSArticleStatus(articleId: article.id, sourceID: article.sourceId, identityVersion: RSSIdentity.version, scope: article.scope,
                                isRead: article.isRead, isFavorite: article.isFavorite,
                                lastOpenedAt: article.lastOpenedAt, readerScrollY: article.readerScrollY)
    }

    var firestoreArticleStatusesSnapshot: [RSSArticleStatus] {
        Array(articleStatuses.values)
    }

    func markRead(articleId: String, isRead: Bool) {
        guard let article = article(id: articleId) else { return }
        let articleId = article.id
        var status = self.status(for: articleId) ?? RSSArticleStatus(articleId: articleId)
        guard status.isRead != isRead else { return }
        let isEphemeral = ephemeralSearchArticleIDs.contains(articleId)
        status.sourceID = article.sourceId
        status.identityVersion = RSSIdentity.version
        status.scope = isEphemeral ? nil : article.scope
        status.isRead = isRead
        if isRead {
            status.lastOpenedAt = Date()
        }
        articleStatuses[articleId] = status
        updateCachedArticle(articleId: articleId, status: status, previousRead: !isRead)
        if !isEphemeral {
            save(.statuses)
        }
        if isRead {
            RSSNotificationManager.shared.removeDeliveredNotification(articleID: articleId)
        }
    }

    func updateReaderScrollY(articleId: String, scrollY: Double) {
        guard scrollY.isFinite, let article = article(id: articleId) else { return }
        let articleId = article.id
        var status = self.status(for: articleId) ?? RSSArticleStatus(articleId: articleId)
        let normalizedScrollY = max(0, scrollY)
        guard abs(status.readerScrollY - normalizedScrollY) > 1 else { return }
        status.sourceID = article.sourceId
        status.identityVersion = RSSIdentity.version
        status.scope = article.scope
        status.readerScrollY = normalizedScrollY
        articleStatuses[articleId] = status
        updateCachedArticle(articleId: articleId, status: status)
        save(.statuses)
    }

    func toggleFavorite(articleId: String) {
        guard let article = article(id: articleId) else { return }
        let articleId = article.id
        var status = self.status(for: articleId) ?? RSSArticleStatus(articleId: articleId)
        status.sourceID = article.sourceId
        status.identityVersion = RSSIdentity.version
        status.scope = article.scope
        status.isFavorite.toggle()
        articleStatuses[articleId] = status
        updateCachedArticle(articleId: articleId, status: status)
        save(.statuses)
    }

    func markAllRead(sourceID: String? = nil, isRead: Bool = true) {
        let articles = sourceID.map { self.articles(for: $0) } ?? allArticles()
        markAllRead(articleIDs: articles.map(\.id), isRead: isRead)
    }

    func markAllRead(in folder: RSSFolder, isRead: Bool = true) {
        let privacy = privacyStore.rssPrivacySnapshot
        let isPrivateGroup = privacy.isGroupPrivate(folder.name)
        let ids = sources(in: folder)
            .filter { isPrivateGroup || !privacy.isPrivate($0) }
            .flatMap { articles(for: $0.id).map(\.id) }
        markAllRead(articleIDs: ids, isRead: isRead)
    }

    func markAllRead(smartFeed: RSSSmartFeedKind, isRead: Bool = true) {
        markAllRead(articleIDs: articles(for: smartFeed).map(\.id), isRead: isRead)
    }

    func markAllRead(articleIDs: [String], isRead: Bool = true) {
        guard !articleIDs.isEmpty else { return }

        let now = Date()
        var changed = false
        for articleID in articleIDs {
            guard let article = article(id: articleID) else { continue }
            let articleID = article.id
            var status = self.status(for: articleID) ?? RSSArticleStatus(articleId: articleID)
            guard status.isRead != isRead else { continue }
            changed = true
            status.sourceID = article.sourceId
            status.identityVersion = RSSIdentity.version
            status.scope = article.scope
            status.isRead = isRead
            if isRead {
                status.lastOpenedAt = now
            }
            articleStatuses[articleID] = status
            updateCachedArticle(articleId: articleID, status: status, previousRead: !isRead)
        }
        guard changed else { return }
        save(.statuses)
        if isRead {
            RSSNotificationManager.shared.removeDeliveredNotifications(articleIDs: articleIDs)
        }
    }

    /// Counted through the status overlay directly. `articles(for:)` copies every article to
    /// apply its status and sorts them; the counts are read in the root view's body (the RSS
    /// badge) and per row of the RSS list, so that was ~7.6 ms per total over 10 000
    /// articles (Debug simulator). Same answer: `applying(status:)` takes `isRead` from the
    /// status when there is one.
    func unreadCount(for sourceID: String) -> Int {
        articleIndex.unreadCounts[sourceID, default: 0]
    }

    private func isRead(_ article: RSSArticleRecord) -> Bool {
        articleStatuses[article.id]?.isRead ?? article.isRead
    }

    func unreadCount(for folder: RSSFolder, privacy: PrivacySettingsStore.RSSPrivacySnapshot? = nil) -> Int {
        let effective = privacy ?? privacyStore.rssPrivacySnapshot
        return sources(in: folder).reduce(0) { partial, source in
            guard !effective.isPrivate(source) else { return partial }
            return partial + unreadCount(for: source.id)
        }
    }

    func unreadCount(for smartFeed: RSSSmartFeedKind,
                     privacy: PrivacySettingsStore.RSSPrivacySnapshot? = nil) -> Int {
        let effective = privacy ?? privacyStore.rssPrivacySnapshot
        var count = 0
        for source in sources where !effective.isPrivate(source) {
            for (index, article) in (cachedArticlesBySource[source.id] ?? []).enumerated()
                where articleIndex.locations[article.id]?.index == index && article.scope?.kind != .search && !isRead(article) {
                switch smartFeed {
                case .today:
                    if Calendar.current.isDateInToday(article.pubDate ?? article.fetchedAt) { count += 1 }
                case .allUnread:
                    count += 1
                case .starred:
                    if articleStatuses[article.id]?.isFavorite ?? article.isFavorite { count += 1 }
                }
            }
        }
        return count
    }

    func totalUnreadCount(privacy: PrivacySettingsStore.RSSPrivacySnapshot? = nil) -> Int {
        let effective = privacy ?? privacyStore.rssPrivacySnapshot
        return sources.reduce(0) { partial, source in
            guard !effective.isPrivate(source) else { return partial }
            return partial + unreadCount(for: source.id)
        }
    }

    /// 后台计算未读角标并更新系统通知角标，避免在主线程遍历全部源与文章。
    func refreshNotificationBadge() {
        let sourcesSnapshot = sources
        let unreadCountsSnapshot = articleIndex.unreadCounts
        let privacy = privacyStore.rssPrivacySnapshot
        Task.detached(priority: .utility) {
            let unread = SourcePerfTrace.span("rss.badge.compute", "main=\(Thread.isMainThread) sources=\(sourcesSnapshot.count)") {
                sourcesSnapshot.reduce(0) { partial, source in
                    guard !privacy.isPrivate(source) else { return partial }
                    return partial + unreadCountsSnapshot[source.id, default: 0]
                }
            }
            RSSNotificationManager.shared.updateBadge(unreadCount: unread)
        }
    }

    /// 将源设为私密后在后台收集文章 ID 并清理已送达的新文章通知，同时刷新角标。
    func pruneDeliveredNotifications(for sourceIDs: [String]) {
        guard !sourceIDs.isEmpty else {
            refreshNotificationBadge()
            return
        }
        let targetIDs = Set(sourceIDs)
        let recordsBySource = targetIDs.compactMap { cachedArticlesBySource[$0] }
        Task.detached(priority: .utility) {
            let articleIDs = SourcePerfTrace.span("rss.notifications.prune", "main=\(Thread.isMainThread) sources=\(targetIDs.count)") {
                recordsBySource.flatMap { $0.map(\.id) }
            }
            if !articleIDs.isEmpty {
                RSSNotificationManager.shared.removeDeliveredNotifications(articleIDs: articleIDs)
            }
        }
        refreshNotificationBadge()
    }

    func pruneDeliveredNotifications(forGroupNamed groupName: String) {
        guard let targetKey = PrivacySettingsStore.canonicalGroupKey(groupName) else {
            refreshNotificationBadge()
            return
        }
        let sourcesSnapshot = sources
        let articlesSnapshot = cachedArticlesBySource
        Task.detached(priority: .utility) {
            let articleIDs = SourcePerfTrace.span("rss.notifications.prune-group", "main=\(Thread.isMainThread) sources=\(sourcesSnapshot.count)") {
                let targetIDs = sourcesSnapshot.compactMap { source -> String? in
                    PrivacySettingsStore.canonicalGroupKey(source.sourceGroup) == targetKey ? source.id : nil
                }
                return targetIDs.flatMap { (articlesSnapshot[$0] ?? []).map(\.id) }
            }
            if !articleIDs.isEmpty {
                RSSNotificationManager.shared.removeDeliveredNotifications(articleIDs: articleIDs)
            }
        }
        refreshNotificationBadge()
    }

    func lastFetchedAt(for sourceID: String) -> Date? {
        feedMetadataBySource[sourceID]?.lastFetchedAt ?? cachedArticlesBySource[sourceID]?.map(\.fetchedAt).max()
    }

    func feedMetadata(for sourceID: String) -> RSSFeedFetchMetadata? {
        feedMetadataBySource[sourceID]
    }

    /// Drops cached conditional-GET metadata (etag/last-modified) for a source.
    /// Call this when the feed URL changes so the next fetch is unconditional and
    /// a stale validator can't trigger a false `notModified` against the new URL.
    func clearFeedMetadata(for sourceID: String) {
        guard feedMetadataBySource[sourceID] != nil else { return }
        feedMetadataBySource[sourceID] = nil
        save(.feedMetadata)
    }

    func searchArticles(query: String) -> [RSSArticleRecord] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let allArticles = sources.flatMap { articles(for: $0.id) }
        guard !trimmed.isEmpty else {
            return allArticles
        }
        return allArticles.filter { article in
            let sourceName = sources.first(where: { $0.id == article.sourceId })?.name ?? ""
            return article.title.localizedCaseInsensitiveContains(trimmed)
                || article.summary.localizedCaseInsensitiveContains(trimmed)
                || sourceName.localizedCaseInsensitiveContains(trimmed)
                || (article.author?.localizedCaseInsensitiveContains(trimmed) ?? false)
        }
    }

    func article(id articleID: String) -> RSSArticleRecord? {
        let resolvedID: String
        if articleIndex.locations[articleID] != nil { resolvedID = articleID }
        else if let aliases = articleIndex.legacyIDs[articleID], aliases.count == 1, let only = aliases.first { resolvedID = only }
        else { return nil }
        guard let location = articleIndex.locations[resolvedID], source(id: location.sourceID) != nil,
              let records = cachedArticlesBySource[location.sourceID], records.indices.contains(location.index) else { return nil }
        return records[location.index].applying(status: articleStatuses[resolvedID])
    }

    func source(id sourceID: String) -> RSSSource? {
        sources.first { $0.id == sourceID }
    }

    /// 生成验活结果页时，在后台校验每条结果是否仍属于当前请求修订。
    struct RequestRevisions: Equatable, Sendable {
        let global: UInt64
        let sources: [String: UInt64]
        let authentication: [String: UInt64]

        func matches(_ ticket: RSSRequestTicket) -> Bool {
            ticket.configurationRevision == max(global, sources[ticket.sourceID, default: 0])
                && ticket.authenticationRevision == authentication[ticket.sourceID, default: 0]
        }
    }

    var requestRevisions: RequestRevisions? {
        guard restoreTransaction == nil else { return nil }
        return .init(global: globalRuntimeRevision, sources: sourceRuntimeRevisions, authentication: authenticationRevisions)
    }

    func requestTicket(for sourceID: String, allowsDisabledDiagnostic: Bool = false) -> RSSRequestTicket? {
        guard restoreTransaction == nil, source(id: sourceID) != nil else { return nil }
        return .init(sourceID: sourceID, configurationRevision: runtimeRevision(for: sourceID),
                     authenticationRevision: authenticationRevision(for: sourceID), allowsDisabledDiagnostic: allowsDisabledDiagnostic)
    }

    func accepts(_ ticket: RSSRequestTicket) -> Bool {
        guard let source = source(id: ticket.sourceID), source.enabled || ticket.allowsDisabledDiagnostic else { return false }
        return requestTicket(for: ticket.sourceID, allowsDisabledDiagnostic: ticket.allowsDisabledDiagnostic) == ticket
    }

    func authenticationChanged(for sourceID: String) {
        objectWillChange.send()
        clearFeedMetadata(for: sourceID)
        authenticationRevisions[sourceID, default: 0] &+= 1
        invalidateRuntimes(for: sourceID)
    }

    func variables(for sourceID: String) -> [String: String] { sourceVariables[sourceID] ?? [:] }

    func runtimeSnapshot(for source: RSSSource) throws -> RSSRuntimeSnapshot {
        guard !unreadableFiles.contains("rss_runtime_variables.json") else { throw ScraperError.runtimeStateUnavailable }
        return .init(variableJSON: sourceOptionJSON[source.id] ?? source.variable, values: variables(for: source.id),
              variableIsStored: sourceOptionJSON[source.id] != nil)
    }

    func mergeRuntimeSnapshot(_ value: RSSRuntimeSnapshot, ticket: RSSRequestTicket, runtime: RSSRuntimeState) -> Bool {
        guard !Task.isCancelled, accepts(ticket), runtime.isCurrent else { return false }
        var files: StoredFiles = []
        if (sourceVariables[ticket.sourceID] ?? [:]) != value.values {
            sourceVariables[ticket.sourceID] = value.values
            files.insert(.variables)
        }
        if value.variableIsStored && sourceOptionJSON[ticket.sourceID] != value.variableJSON {
            sourceOptionJSON[ticket.sourceID] = value.variableJSON
            files.insert(.variables)
        }
        // 脚本变量属于刷新结果；用户显式修改仍由 save 立即提交。
        if !files.isEmpty { saveRefreshResult(files) }
        return true
    }

    /// 用户在源设置里编辑的源变量（Legado `setVariable`）；和脚本写入的是同一份，修订后旧请求失效。
    func setSourceVariableJSON(_ value: String, for sourceID: String) throws {
        guard !unreadableFiles.contains("rss_runtime_variables.json") else { throw ScraperError.runtimeStateUnavailable }
        guard source(id: sourceID) != nil else { throw CancellationError() }
        guard sourceOptionJSON[sourceID] != value else { return }
        objectWillChange.send()
        sourceOptionJSON[sourceID] = value
        clearFeedMetadata(for: sourceID)
        configurationRevision &+= 1
        sourceRuntimeRevisions[sourceID] = configurationRevision
        invalidateRuntimes(for: sourceID)
        save(.variables)
    }

    func setVariables(_ values: [String: String], for sourceID: String) {
        guard source(id: sourceID) != nil, (sourceVariables[sourceID] ?? [:]) != values else { return }
        objectWillChange.send()
        sourceVariables[sourceID] = values
        clearFeedMetadata(for: sourceID)
        configurationRevision &+= 1
        sourceRuntimeRevisions[sourceID] = configurationRevision
        invalidateRuntimes(for: sourceID)
        save(.variables)
    }

    func updateFullText(articleId: String, text: String, html: String? = nil, fetchedAt: Date = Date(),
                        isPartial: Bool = false, variables: [String: String]? = nil) {
        guard let existing = article(id: articleId), existing.fullText != text || existing.fullTextHTML != html
                || (existing.fullTextIsPartial ?? false) != isPartial || (variables != nil && existing.variables != variables) else { return }
        let articleId = existing.id
        for sourceID in cachedArticlesBySource.keys {
            guard let index = cachedArticlesBySource[sourceID]?.firstIndex(where: { $0.id == articleId }) else {
                continue
            }
            cachedArticlesBySource[sourceID]?[index].fullText = text
            cachedArticlesBySource[sourceID]?[index].fullTextHTML = html
            cachedArticlesBySource[sourceID]?[index].fullTextFetchedAt = fetchedAt
            cachedArticlesBySource[sourceID]?[index].fullTextIsPartial = isPartial
            if let variables { cachedArticlesBySource[sourceID]?[index].variables = variables }
        }
        save(.articles)
    }

    private var pendingMediaSave: (key: String, start: Double, since: ContinuousClock.Instant)?

    func updateMediaProgress(articleID: String, attachmentKey: String, position: Double,
                             duration: Double? = nil, force: Bool = true) {
        guard position.isFinite, position >= 0, let article = article(id: articleID),
              duration == nil || (duration!.isFinite && duration! >= 0) else { return }
        let articleID = article.id
        var status = self.status(for: articleID) ?? RSSArticleStatus(articleId: articleID)
        let key = RSSIdentity.attachment(articleID: articleID, key: attachmentKey)
        let progress = RSSMediaProgress(position: position, duration: duration)
        let previous = status.mediaProgress?[key]
        guard previous != progress else {
            if force, pendingMediaSave != nil { save(.statuses) }
            return
        }
        status.sourceID = article.sourceId
        status.identityVersion = RSSIdentity.version
        status.scope = article.scope
        if status.mediaProgress == nil { status.mediaProgress = [:] }
        status.mediaProgress?[key] = progress
        articleStatuses[articleID] = status
        // 沿用书架音频的 30 秒进度差和 60 秒时间上限；最终位置始终由文章状态持有。
        if !force {
            if pendingMediaSave == nil { pendingMediaSave = (key, previous?.position ?? 0, .now) }
            if let pendingMediaSave, pendingMediaSave.key == key,
               abs(position - pendingMediaSave.start) < 30,
               pendingMediaSave.since.duration(to: .now) < .seconds(60) { return }
        }
        save(.statuses)
    }

    private func updateCachedArticle(articleId: String, status: RSSArticleStatus, previousRead: Bool? = nil) {
        guard let location = articleIndex.locations[articleId],
              let records = cachedArticlesBySource[location.sourceID], records.indices.contains(location.index) else { return }
        let old = records[location.index]
        if let previousRead, previousRead != status.isRead, old.scope?.kind != .search {
            articleIndex.unreadCounts[location.sourceID, default: 0] += status.isRead ? -1 : 1
        }
        cachedArticlesBySource[location.sourceID]?[location.index] = old.applying(status: status)
    }

    private struct ArticleIndex: Sendable {
        var locations: [String: (sourceID: String, index: Int)] = [:]
        var legacyIDs: [String: Set<String>] = [:]
        var unreadCounts: [String: Int] = [:]

        init(records: [String: [RSSArticleRecord]] = [:], statuses: [String: RSSArticleStatus] = [:]) {
            for (id, articles) in records { update(articles, replacing: [], for: id, statuses: statuses) }
        }

        mutating func update(_ records: [RSSArticleRecord], replacing old: [RSSArticleRecord],
                             for sourceID: String, statuses: [String: RSSArticleStatus]) {
            for record in old {
                locations[record.id] = nil
                if let legacy = record.legacyID {
                    legacyIDs[legacy]?.remove(record.id)
                    if legacyIDs[legacy]?.isEmpty == true { legacyIDs[legacy] = nil }
                }
            }
            var unread = 0
            for (index, record) in records.enumerated() {
                if locations[record.id] == nil {
                    locations[record.id] = (sourceID, index)
                    if record.scope?.kind != .search, !(statuses[record.id]?.isRead ?? record.isRead) { unread += 1 }
                }
                if let legacy = record.legacyID { legacyIDs[legacy, default: []].insert(record.id) }
            }
            unreadCounts[sourceID] = unread
        }
    }

    private func indexArticles(_ records: [RSSArticleRecord], replacing old: [RSSArticleRecord], for sourceID: String) {
        articleIndex.update(records, replacing: old, for: sourceID, statuses: articleStatuses)
    }

    private func rebuildArticleIndex() {
        articleIndex = ArticleIndex(records: cachedArticlesBySource, statuses: articleStatuses)
    }

    private func applyFeedInfo(_ feedInfo: RSSFeedInfo?, to sourceID: String) {
        guard let feedInfo,
              let index = sources.firstIndex(where: { $0.id == sourceID }) else {
            return
        }

        var source = sources[index]
        var didChange = false
        let baseURL = URL(string: source.url)

        if let homepageURL = normalizedURLString(feedInfo.homepageURL, relativeTo: baseURL),
           source.homepageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            source.homepageURL = homepageURL
            didChange = true
        }

        let iconBaseURL = source.homepageURL.flatMap(URL.init(string:)) ?? baseURL
        if let faviconURL = normalizedURLString(feedInfo.faviconURL, relativeTo: iconBaseURL),
           source.faviconURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false {
            source.faviconURL = faviconURL
            didChange = true
        }

        if let title = feedInfo.title?.trimmingCharacters(in: .whitespacesAndNewlines),
           !title.isEmpty,
           shouldReplaceSourceName(source.name, url: source.url) {
            source.name = title
            didChange = true
        }

        if didChange {
            mutateSources(invalidating: [sourceID]) { sources[index] = source }
            saveRefreshResult(.sources)
        }
    }

    private func normalizedURLString(_ value: String?, relativeTo baseURL: URL?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }

        if let url = URL(string: value), url.scheme != nil {
            return url.absoluteString
        }
        return URL(string: value, relativeTo: baseURL)?.absoluteURL.absoluteString
    }

    private func shouldReplaceSourceName(_ name: String, url: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed == url
    }

    private func sources(inFolderNamed folderName: String?) -> [RSSSource] {
        let normalizedName = normalizedFolderName(folderName)
        return sources
            .filter { sourceGroup($0.sourceGroup, matches: normalizedName) }
            .sorted { lhs, rhs in
                if lhs.sortOrder == rhs.sortOrder {
                    return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
                }
                return lhs.sortOrder < rhs.sortOrder
            }
    }

    private func normalizedFolderName(_ value: String?) -> String? {
        guard let name = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !name.isEmpty else {
            return nil
        }
        return name
    }

    private func sourceGroup(_ sourceGroup: String?, matches folderName: String?) -> Bool {
        switch (normalizedFolderName(sourceGroup), normalizedFolderName(folderName)) {
        case (nil, nil):
            return true
        case let (lhs?, rhs?):
            return lhs.caseInsensitiveCompare(rhs) == .orderedSame
        default:
            return false
        }
    }

    @discardableResult
    private func ensureFolderExists(named name: String) -> Bool {
        guard let name = normalizedFolderName(name),
              !folders.contains(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) else {
            return false
        }
        folders.append(RSSFolder(name: name, sortOrder: nextFolderSortOrder()))
        return true
    }

    private func nextFolderSortOrder() -> Int {
        (folders.map(\.sortOrder).max() ?? -1) + 1
    }

    private func nextSourceSortOrder(inFolderNamed folderName: String?) -> Int {
        let normalizedName = normalizedFolderName(folderName)
        return (sources
            .filter { normalizedFolderName($0.sourceGroup) == normalizedName }
            .map(\.sortOrder)
            .max() ?? -1) + 1
    }

    private struct StorageSnapshot: Sendable {
        var sources: [RSSSource]
        var folders: [RSSFolder]
        var records: [String: [RSSArticleRecord]]
        var statuses: [String: RSSArticleStatus]
        var metadata: [String: RSSFeedFetchMetadata]
        var runtime: RSSRuntimeStateFile?
        var index: ArticleIndex
        var unreadable: Set<String>
        var repairedFolders: Bool
    }

    @concurrent
    private nonisolated static func readOnLaunch(_ directory: URL) async -> StorageSnapshot {
        SourcePerfTrace.span("rss.startup", "main=\(Thread.isMainThread)", thresholdMs: 0) {
            readStorage(directory)
        }
    }

    private nonisolated static func readStorage(_ directory: URL) -> StorageSnapshot {
        var unreadable = Set<String>()
        func read<T: Decodable>(_ type: T.Type, _ filename: String) -> T? {
            load(type, from: directory.appendingPathComponent(filename), unreadableFiles: &unreadable)
        }
        let sources = read([RSSSource].self, "rss_sources.json") ?? []
        var folders = read([RSSFolder].self, "rss_folders.json") ?? []
        let records = read([String: [RSSArticleRecord]].self, "rss_articles.json") ?? [:]
        let statuses = read([String: RSSArticleStatus].self, "rss_article_status.json") ?? [:]
        let metadata = read([String: RSSFeedFetchMetadata].self, "rss_feed_metadata.json") ?? [:]
        let runtime = read(RSSRuntimeStateFile.self, "rss_runtime_variables.json")
        let originalCount = folders.count
        for source in sources {
            guard let group = source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !group.isEmpty, !folders.contains(where: { $0.name.caseInsensitiveCompare(group) == .orderedSame }) else { continue }
            let order = (folders.lazy.map(\.sortOrder).max() ?? -1) + 1
            folders.append(RSSFolder(name: group, sortOrder: order))
        }
        return StorageSnapshot(sources: sources, folders: folders, records: records, statuses: statuses,
                               metadata: metadata, runtime: runtime, index: ArticleIndex(records: records, statuses: statuses),
                               unreadable: unreadable, repairedFolders: folders.count != originalCount)
    }

    private func apply(_ snapshot: StorageSnapshot) {
        unreadableFiles = snapshot.unreadable
        sources = snapshot.sources
        folders = snapshot.folders
        cachedArticlesBySource = snapshot.records
        articleStatuses = snapshot.statuses
        feedMetadataBySource = snapshot.metadata
        sourceVariables = snapshot.runtime?.values ?? [:]
        sourceOptionJSON = snapshot.runtime?.options ?? [:]
        articleIndex = snapshot.index
        if snapshot.repairedFolders && !unreadableFiles.contains("rss_folders.json") { save(.folders) }
    }

    func replaceFromSync(
        sources syncedSources: [RSSSource]?,
        folders syncedFolders: [RSSFolder]?,
        articleStatuses syncedStatuses: [RSSArticleStatus]?
    ) {
        if let syncedSources {
            sources = syncedSources
        }
        if let syncedFolders {
            folders = syncedFolders
        }
        if let syncedStatuses {
            articleStatuses = Dictionary(syncedStatuses.map { ($0.articleId, $0) }, uniquingKeysWith: { first, _ in first })
        }
        rebuildArticleIndex()
        save()
    }

    /// The files `save` writes. Each is one JSON document; the article file holds every
    /// cached article of every feed and is by far the largest.
    struct StoredFiles: OptionSet {
        let rawValue: Int
        static let sources = StoredFiles(rawValue: 1 << 0)
        static let folders = StoredFiles(rawValue: 1 << 1)
        static let articles = StoredFiles(rawValue: 1 << 2)
        static let statuses = StoredFiles(rawValue: 1 << 3)
        static let feedMetadata = StoredFiles(rawValue: 1 << 4)
        static let variables = StoredFiles(rawValue: 1 << 5)
        static let all: StoredFiles = [.sources, .folders, .articles, .statuses, .feedMetadata, .variables]
    }

    /// Runs one refresh of many feeds and writes what it changed once, at the end.
    ///
    /// Each feed's merge used to write all five files, the article file included: 189 feeds
    /// refreshed hourly in the background wrote 1084 MB a day (Crashlytics d88da8b2,
    /// MetricKit disk-write-exception, 2026-10-19). The end write also runs when the refresh
    /// is cancelled — a background task expiring — so nothing merged is lost.
    func performRefreshBatch<T>(_ body: () async -> T) async -> T {
        refreshBatchDepth += 1
        let result = await body()
        refreshBatchDepth -= 1
        if refreshBatchDepth == 0 {
            if !pendingRefreshFiles.isEmpty { save(pendingRefreshFiles) }
            // 写入错误由drainPersistence记录并保留；服务读取persistenceFailed返回失败。
            await persistenceTask?.value
        }
        return result
    }

    private var refreshBatchDepth = 0
    private var pendingRefreshFiles: StoredFiles = []
    /// Writes of each file since launch, for tests.
    private(set) var writeCounts: [String: Int] = [:]

    /// A refresh result's write: deferred to the end of a running `performRefreshBatch`.
    private func saveRefreshResult(_ files: StoredFiles) {
        if refreshBatchDepth > 0 {
            pendingRefreshFiles.formUnion(files)
        } else {
            save(files)
        }
    }

    /// Writes `files` now, together with any refresh result still waiting, so a user's
    /// change in the middle of a refresh is not written ahead of an older state of a file.
    private func save(_ files: StoredFiles = .all) {
        let files = files.union(pendingRefreshFiles)
        if files.contains(.statuses) { pendingMediaSave = nil }
        pendingRefreshFiles = []
        dirtyFiles.formUnion(files)
        if persistenceTask == nil {
            persistenceTask = Task { await drainPersistence() }
        }
        if !files.isDisjoint(with: [.articles, .statuses]) {
            RSSNotificationManager.shared.updateBadge(unreadCount: totalUnreadCount())
        }
    }

    private var dirtyFiles: StoredFiles = []
    private var failedFiles: StoredFiles = []
    private var unreadableFiles = Set<String>()
    private var persistenceTask: Task<Void, Never>?
    var persistenceFailed: Bool { !failedFiles.isEmpty || !unreadableFiles.isEmpty }

    func backupData() async throws -> Data {
        try await flushPersistence()
        return try await RSSBackupCodec.encode(sources: sources, folders: folders,
                                               records: cachedArticlesBySource, statuses: articleStatuses)
    }

    /// 仅用于故障注入，模拟一次真实文件写入错误；默认不拦截生产写入。
    #if DEBUG
    var persistenceWriteFailure: (@Sendable (String) -> Bool)?
    #endif

    /// 仅在恢复用例内持有的原状态；不是另一份持久owner，也不导出敏感运行数据。
    struct RestoreState {
        let sources: [RSSSource]
        let folders: [RSSFolder]
        let records: [String: [RSSArticleRecord]]
        let statuses: [String: RSSArticleStatus]
        let metadata: [String: RSSFeedFetchMetadata]
        let variables: [String: [String: String]]
        let options: [String: String]
        let authentication: [String: UInt64]
    }

    private var restoreTransaction: UUID?

    var restoreFileTargets: [WebDAVRestoreJournal.Role: URL] {
        let root = storageDirectory
        return Dictionary(uniqueKeysWithValues: WebDAVRestoreJournal.Role.rssFiles.map {
            ($0.0, root.appendingPathComponent($0.1))
        })
    }

    /// 在跨分类IO开始前撤销旧请求，恢复期间不签发新票据；所有RSS恢复共享此边界。
    func withRestoreTransaction<T>(_ operation: @Sendable (RestoreState, UUID) async throws -> T) async throws -> T {
        guard restoreTransaction == nil else { throw RSSImportService.Issue.stalePlan }
        let token = UUID()
        restoreTransaction = token
        configurationRevision &+= 1
        invalidateRuntimes()
        defer { restoreTransaction = nil }
        try await flushPersistence()
        try Task.checkCancellation()
        return try await operation(restoreState(), token)
    }

    private func restoreState() -> RestoreState {
        RestoreState(sources: sources, folders: folders, records: cachedArticlesBySource, statuses: articleStatuses,
            metadata: feedMetadataBySource, variables: sourceVariables, options: sourceOptionJSON,
            authentication: authenticationRevisions)
    }

    func restoreLocalState(_ state: RestoreState) async throws {
        sources = state.sources
        folders = state.folders
        cachedArticlesBySource = state.records
        articleStatuses = state.statuses
        feedMetadataBySource = state.metadata
        sourceVariables = state.variables
        sourceOptionJSON = state.options
        authenticationRevisions = state.authentication
        rebuildArticleIndex()
        save()
        try await flushPersistence()
    }

    /// 先完整校验再修改owner；落盘前备份旧文件，失败后恢复完整本地状态（不能用去敏云快照回滚）。
    func restoreBackup(_ data: Data) async throws {
        try await withRestoreTransaction { _, token in
            try await restoreBackup(data, transaction: token)
        }
    }

    func restoreBackup(_ data: Data, transaction: UUID) async throws {
        guard restoreTransaction == transaction else { throw RSSImportService.Issue.stalePlan }
        let configuration = configurationRevision
        let content = contentRevision
        let snapshot = try await RSSBackupCodec.decode(data)
        let records = await RSSBackupCodec.materialize(snapshot)
        try Task.checkCancellation()
        try await flushPersistence()
        try await Self.backupBeforeRestore(directory: storageDirectory)
        try Task.checkCancellation()
        guard configuration == configurationRevision, content == contentRevision else {
            throw RSSImportService.Issue.stalePlan
        }
        let previous = restoreState()
        sources = snapshot.sources
        folders = snapshot.folders
        cachedArticlesBySource = records
        articleStatuses = Dictionary(uniqueKeysWithValues: snapshot.statuses.map { ($0.articleId, $0) })
        feedMetadataBySource = [:]
        sourceVariables = [:]
        sourceOptionJSON = [:]
        authenticationRevisions = [:]
        rebuildArticleIndex()
        save()
        do { try await flushPersistence() }
        catch {
            let original = error
            do { try await restoreLocalState(previous) }
            catch {
                AppLogger.sync("RSS restore rollback failed; original files retained in rss-restore-backups", level: .fault)
                throw RSSBackupCodec.Failure.rollbackFailed
            }
            throw original
        }
    }

    private nonisolated static func backupBeforeRestore(directory: URL) async throws {
        let files = ["rss_sources.json", "rss_folders.json", "rss_articles.json", "rss_article_status.json",
                     "rss_feed_metadata.json", "rss_runtime_variables.json"]
        let target = directory.appendingPathComponent("rss-restore-backups", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        for file in files {
            let source = directory.appendingPathComponent(file)
            if FileManager.default.fileExists(atPath: source.path) {
                try FileManager.default.copyItem(at: source, to: target.appendingPathComponent(file))
            }
        }
    }

    func importSnapshot() -> RSSImportService.Snapshot {
        .init(revision: configurationRevision, sources: sources, folders: folders)
    }

    /// 检查比较期间的修改，发布一次，再等待真实落盘；首次抓取不属于此事务。
    func commitImport(_ changes: RSSImportService.Changes) async throws {
        try Task.checkCancellation()
        guard changes.revision == configurationRevision else { throw RSSImportService.Issue.stalePlan }
        guard unreadableFiles.isEmpty else { throw RSSImportService.Issue.persistence }
        if !changes.changedIDs.isEmpty {
            let foldersChanged = folders.count != changes.folders.count
            mutateSources(invalidating: changes.changedIDs) { sources = changes.sources }
            if foldersChanged { folders = changes.folders }
            var files: StoredFiles = foldersChanged ? [.sources, .folders] : .sources
            for id in changes.changedIDs where feedMetadataBySource[id] != nil {
                feedMetadataBySource[id] = nil
                files.insert(.feedMetadata)
            }
            save(files)
        }
        try await flushPersistence()
    }

    func flushPersistence() async throws {
        if pendingMediaSave != nil { save(.statuses) }
        await persistenceTask?.value
        guard !persistenceFailed else { throw RSSImportService.Issue.persistence }
    }

    /// 失败快照不会标成已保存；重试使用当前owner数据而非旧导入快照。
    func retryPersistence() async throws {
        if !failedFiles.isEmpty { save(failedFiles) }
        try await flushPersistence()
    }

    private struct DiskSnapshot: Sendable {
        var sources: [RSSSource]?
        var folders: [RSSFolder]?
        var articles: [String: [RSSArticleRecord]]?
        var statuses: [String: RSSArticleStatus]?
        var metadata: [String: RSSFeedFetchMetadata]?
        var variables: RSSRuntimeStateFile?
        var directory: URL
        var writeFailure: (@Sendable (String) -> Bool)? = nil
    }

    /// 清理隐私模式远程搜索的临时内存结果，退出来源页时调用。
    func clearEphemeralSearchArticles(for sourceID: String) {
        guard !ephemeralSearchArticleIDs.isEmpty,
              let existing = cachedArticlesBySource[sourceID],
              existing.contains(where: { ephemeralSearchArticleIDs.contains($0.id) }) else { return }
        let kept = existing.filter { !ephemeralSearchArticleIDs.contains($0.id) }
        let removedIDs = Set(existing.map(\.id)).subtracting(kept.map(\.id))
        ephemeralSearchArticleIDs.subtract(removedIDs)
        for id in removedIDs where articleStatuses[id]?.isFavorite != true {
            articleStatuses[id] = nil
        }
        cachedArticlesBySource[sourceID] = kept
        indexArticles(kept, replacing: existing, for: sourceID)
    }

    private func persistableArticlesSnapshot() -> [String: [RSSArticleRecord]] {
        guard !ephemeralSearchArticleIDs.isEmpty else { return cachedArticlesBySource }
        let ephemeral = ephemeralSearchArticleIDs
        return cachedArticlesBySource.mapValues { records in
            records.filter { !ephemeral.contains($0.id) }
        }
    }

    private func persistableStatusesSnapshot() -> [String: RSSArticleStatus] {
        guard !ephemeralSearchArticleIDs.isEmpty else { return articleStatuses }
        let ephemeral = ephemeralSearchArticleIDs
        return articleStatuses.filter { id, status in
            !ephemeral.contains(id) || status.isFavorite
        }.mapValues { status in
            guard ephemeral.contains(status.articleId) else { return status }
            var sanitized = status
            sanitized.scope = nil
            return sanitized
        }
    }

    private func drainPersistence() async {
        // 场景退出时给已排队的有限写入保留系统后台时间，不在主线程同步等待磁盘。
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "RSS persistence")
        defer {
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
        }
        while !dirtyFiles.isEmpty {
            let files = dirtyFiles.union(failedFiles)
            dirtyFiles = []
            var snapshot = DiskSnapshot(
                sources: files.contains(.sources) ? sources : nil,
                folders: files.contains(.folders) ? folders : nil,
                articles: files.contains(.articles) ? persistableArticlesSnapshot() : nil,
                statuses: files.contains(.statuses) ? persistableStatusesSnapshot() : nil,
                metadata: files.contains(.feedMetadata) ? feedMetadataBySource : nil,
                variables: files.contains(.variables) ? RSSRuntimeStateFile(values: sourceVariables, options: sourceOptionJSON) : nil,
                directory: storageDirectory
            )
            #if DEBUG
            snapshot.writeFailure = persistenceWriteFailure
            #endif
            let results = await Self.write(snapshot, excluding: unreadableFiles)
            failedFiles = []
            for (file, success) in results {
                let kind: StoredFiles
                switch file {
                case "rss_sources.json": kind = .sources
                case "rss_folders.json": kind = .folders
                case "rss_articles.json": kind = .articles
                case "rss_article_status.json": kind = .statuses
                case "rss_runtime_variables.json": kind = .variables
                default: kind = .feedMetadata
                }
                if success { writeCounts[file, default: 0] += 1 } else { failedFiles.insert(kind) }
            }
        }
        persistenceTask = nil
    }

    private nonisolated static func write(_ snapshot: DiskSnapshot, excluding: Set<String>) async -> [(String, Bool)] {
        SourcePerfTrace.span("rss.persist", "main=\(Thread.isMainThread) sources=\(snapshot.sources?.count ?? 0)") {
            var results: [(String, Bool)] = []
            func write<Value: Encodable>(_ value: Value?, _ file: String) {
                guard let value else { return }
                guard !excluding.contains(file), snapshot.writeFailure?(file) != true else { results.append((file, false)); return }
                do {
                    let data = try JSONEncoder().encode(value)
                    try FileManager.default.createDirectory(at: snapshot.directory, withIntermediateDirectories: true)
                    try data.write(to: snapshot.directory.appendingPathComponent(file), options: .atomic)
                    results.append((file, true))
                } catch {
                    // 编码错误也可能携带配置内容，只记录固定文件名与错误域/码。
                    let failure = error as NSError
                    AppLogger.info("RSS persistence failed", context: ["file": file, "domain": failure.domain, "code": failure.code], level: .error)
                    results.append((file, false))
                }
            }
            write(snapshot.sources, "rss_sources.json")
            write(snapshot.folders, "rss_folders.json")
            write(snapshot.articles, "rss_articles.json")
            write(snapshot.statuses, "rss_article_status.json")
            write(snapshot.metadata, "rss_feed_metadata.json")
            write(snapshot.variables, "rss_runtime_variables.json")
            return results
        }
    }

    private nonisolated static func load<T: Decodable>(_ type: T.Type, from url: URL, unreadableFiles: inout Set<String>) -> T? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        do {
            let value = try JSONDecoder().decode(type, from: Data(contentsOf: url))
            if let configs = value as? [RSSSource], configs.contains(where: { $0.configurationVersion != nil && $0.configurationVersion != 1 }) {
                throw RSSBackupCodec.Failure.unsupportedVersion
            }
            return value
        } catch {
            unreadableFiles.insert(url.lastPathComponent)
            let failure = error as NSError
            AppLogger.info("RSS storage could not be read", context: ["file": url.lastPathComponent, "domain": failure.domain, "code": failure.code], level: .error)
            return nil
        }
    }
}
