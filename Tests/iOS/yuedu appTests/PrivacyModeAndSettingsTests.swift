import Foundation
import Testing
@testable import yuedu_app

@Suite("临时隐私模式与历史记录设置", .serialized)
@MainActor
struct PrivacyModeAndSettingsTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "yuedu.test.privacyMode.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("临时隐私模式仅限当前会话，阻止记录新搜索与历史，且不落盘")
    func temporaryPrivacyModeBehavior() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        #expect(!store.isPrivacyModeActive)
        #expect(store.shouldRecordSearchQuery("科幻"))
        #expect(store.shouldRecordReadingHistory())

        store.isPrivacyModeActive = true
        #expect(!store.shouldRecordSearchQuery("科幻"))
        #expect(!store.shouldRecordReadingHistory())

        // 隐私模式下打开过的作品被屏蔽，不会出现在最近阅读/继续阅读中
        store.noteWorkOpened(title: "隐秘作品", author: "作者")
        #expect(store.isWorkHidden(title: "隐秘作品", author: "作者"))

        // 退出隐私模式后，本次访问仍保持不展示，直到正常模式重新打开
        store.isPrivacyModeActive = false
        #expect(store.isWorkHidden(title: "隐秘作品", author: "作者"))
        store.noteWorkOpened(title: "隐秘作品", author: "作者")
        #expect(!store.isWorkHidden(title: "隐秘作品", author: "作者"))

        // 重建实例（模拟冷启动）时临时隐私模式重置为关闭
        store.isPrivacyModeActive = true
        await store.flushPersistence()
        let relaunched = PrivacySettingsStore(defaults: defaults)
        #expect(!relaunched.isPrivacyModeActive)
    }

    @Test("历史记录与显示开关可持久保存并生效")
    func persistentHistorySwitches() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        store.recordSearchHistory = false
        store.recordReadingHistory = false
        store.showRecentSearches = false
        store.showRecentReading = false

        #expect(!store.shouldRecordSearchQuery("任意词"))
        #expect(!store.shouldRecordReadingHistory())
        await store.flushPersistence()

        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(!reloaded.recordSearchHistory)
        #expect(!reloaded.recordReadingHistory)
        #expect(!reloaded.showRecentSearches)
        #expect(!reloaded.showRecentReading)
    }

    @Test("清除搜索与阅读观看历史覆盖书内搜索键、继续阅读时间线，且隔离浏览历史存储")
    func clearHistoryClearsAllKeysAndIsolatesBrowseHistory() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        let isolatedBrowseHistory = BrowseHistoryStore(defaults: defaults)
        isolatedBrowseHistory.record(title: "示例页", url: "https://example.invalid/page")
        #expect(isolatedBrowseHistory.entries.count == 1)

        let bookHistoryKey = RecentSearchQueries.readerBookHistoryKeyPrefix + UUID().uuidString
        defaults.set(RecentSearchQueries(queries: ["A", "B"]).rawValue, forKey: RecentSearchQueries.storageKey)
        defaults.set(RecentSearchQueries(queries: ["书内词"]).rawValue, forKey: bookHistoryKey)
        OffShelfReadRecords.record(title: "视频X", author: "作者", coverUrl: "", defaults: defaults)

        await store.clearSearchHistory(defaults: defaults)
        #expect(defaults.object(forKey: RecentSearchQueries.storageKey) == nil)
        #expect(defaults.object(forKey: bookHistoryKey) == nil)

        let clearTime = Date()
        store.clearReadingAndBrowseHistory(defaults: defaults, browseHistory: isolatedBrowseHistory, now: clearTime)
        #expect(defaults.object(forKey: OffShelfReadRecords.storageKey) == nil)
        #expect(defaults.double(forKey: RecentReadingSelection.clearedAtStorageKey) > 0)
        #expect(isolatedBrowseHistory.entries.isEmpty)

        // 清除时间之前的书架打开记录从继续阅读隐藏，但保留书籍与进度；之后重新打开可恢复
        var oldBook = ReadingBook(title: "旧书", author: "作者", contentFilename: "old.epub")
        oldBook.lastOpenedDate = clearTime.addingTimeInterval(-30)
        oldBook.currentPosition = 0.65
        #expect(store.isBookClearedFromReadingHistory(oldBook))
        #expect(oldBook.currentPosition == 0.65)

        oldBook.lastOpenedDate = clearTime.addingTimeInterval(30)
        #expect(!store.isBookClearedFromReadingHistory(oldBook))
        await store.flushPersistence()
    }

    @Test("隐私模式下 RSS 远程搜索不落盘到 rss_articles.json 或 rss_article_status.json，且不进入智能聚合")
    func privacyModeRSSRemoteSearchNotPersistedOrAggregated() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (defaults, suiteName) = makeDefaults()
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }

        let privacy = PrivacySettingsStore(defaults: defaults)
        let rssStore = RSSStore(storageDirectory: directory, privacyStore: privacy)
        var source = RSSSource(name: "Searchable", url: "https://example.invalid/feed")
        source.searchUrl = "https://example.invalid/search?q={{key}}"
        rssStore.addSource(source)

        privacy.isPrivacyModeActive = true
        let privacyModeAtRequestStart = rssStore.isPrivacyModeActive
        privacy.isPrivacyModeActive = false
        let secretQuery = "top-secret-query-991"
        let searchScope = RSSArticleScope.search(secretQuery)
        let item = RSSItem(id: "hit-1", title: "Secret Hit", link: "https://example.invalid/hit-1",
                           pubDate: Date(), sourceId: source.id)
            .identified(sourceID: source.id, scope: searchScope)
        _ = rssStore.mergeFetchedItems([item], for: source.id, scope: searchScope,
                                       privacyModeAtRequestStart: privacyModeAtRequestStart)

        // 请求在隐私模式中发出，响应在退出模式后才到达，仍只能驻留内存。
        #expect(rssStore.articles(for: source.id, scope: searchScope).map(\.title) == ["Secret Hit"])
        #expect(rssStore.allArticles().isEmpty)
        #expect(rssStore.totalUnreadCount() == 0)

        // 隐私模式下阅读搜索结果，退出隐私模式并触发落盘后，磁盘文件仍不含该搜索词
        privacy.isPrivacyModeActive = true
        rssStore.markRead(articleId: item.id, isRead: true)
        privacy.isPrivacyModeActive = false
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "pub-1", title: "Normal Item", link: "https://example.invalid/pub-1",
                    pubDate: Date(), sourceId: source.id)
        ], for: source.id, scope: .feed)
        try await rssStore.flushPersistence()

        let articlesFile = directory.appendingPathComponent("rss_articles.json")
        let rawArticles = try String(contentsOf: articlesFile, encoding: .utf8)
        #expect(!rawArticles.contains(secretQuery))
        #expect(!rawArticles.contains("Secret Hit"))
        let statusFile = directory.appendingPathComponent("rss_article_status.json")
        if FileManager.default.fileExists(atPath: statusFile.path) {
            let rawStatuses = try String(contentsOf: statusFile, encoding: .utf8)
            #expect(!rawStatuses.contains(secretQuery))
        }

        // 退出源页清理内存中的临时搜索条目
        rssStore.clearEphemeralSearchArticles(for: source.id)
        #expect(rssStore.articles(for: source.id, scope: searchScope).isEmpty)
        await privacy.flushPersistence()
    }

    @Test("隐私模式发起的 RSS 远程搜索在退出隐私模式后才返回，仍不落盘")
    func privacyModeInFlightRSSSessionSearchDoesNotPersistAfterExit() async throws {
        let host = "rss-privacy-search-\(UUID().uuidString.lowercased()).invalid"
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (defaults, suiteName) = makeDefaults()
        let session = RSSPageFixtureProtocol.makeSession()
        let searchJSON = #"{"items":[{"id":"s1","title":"InFlight Secret","date":"2026-11-27 10:00:00"}]}"#
        let (stream, continuation) = AsyncStream<URLRequest>.makeStream()
        RSSPageFixtureProtocol.serve(host: host, sequences: [
            "/search": [.init(body: Data(searchJSON.utf8), contentType: "application/json", held: true)]
        ], events: continuation)
        defer {
            continuation.finish()
            RSSPageFixtureProtocol.release(host: host)
            session.invalidateAndCancel()
            RSSPageFixtureProtocol.remove(host: host)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }

        let privacy = PrivacySettingsStore(defaults: defaults)
        let rssStore = RSSStore(storageDirectory: directory, privacyStore: privacy)
        var source = RSSSource(name: "Searchable", url: "https://\(host)/list")
        source.importedFromLegado = true
        source.searchUrl = "https://\(host)/search?q={{key}}"
        source.ruleArticles = "$.items[*]"
        source.ruleTitle = "$.title"
        source.ruleLink = "/item/{{$.id}}"
        source.rulePubDate = "$.date"
        rssStore.addSource(source)

        privacy.isPrivacyModeActive = true
        let secretQuery = "inflight-secret-404"
        let feedSession = RSSFeedSession(source: source, store: rssStore, session: session, resolvesEntry: false)
        let searchTask = Task { await feedSession.refresh(key: secretQuery) }

        for await request in stream where request.url?.path == "/search" {
            privacy.isPrivacyModeActive = false
            RSSPageFixtureProtocol.release(host: host)
            break
        }
        await searchTask.value

        let searchScope = RSSArticleScope.search(secretQuery)
        let inMemory = await rssStore.scopedArticles(for: source.id, scope: searchScope)
        #expect(inMemory.map(\.title) == ["InFlight Secret"])
        #expect(await rssStore.hasArticles(for: source.id, scope: searchScope))

        // 触发普通文章写入，确认落盘文件中既没有隐私查询词也没有结果条目
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "pub-1", title: "Normal Feed Item", link: "https://\(host)/pub-1",
                    pubDate: Date(), sourceId: source.id)
        ], for: source.id, scope: .feed)
        try await rssStore.flushPersistence()

        let articlesFile = directory.appendingPathComponent("rss_articles.json")
        let rawArticles = try String(contentsOf: articlesFile, encoding: .utf8)
        #expect(rawArticles.contains("Normal Feed Item"))
        #expect(!rawArticles.contains(secretQuery))
        #expect(!rawArticles.contains("InFlight Secret"))
        await privacy.flushPersistence()
    }
}
