import Foundation
import Testing
@testable import yuedu_app

@Suite("私密来源与私密分组跨入口隐藏", .serialized)
@MainActor
struct PrivateSourcePrivacyTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "yuedu.test.privateSources.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("隐私配置损坏时所有来源都按私密处理，原始数据保持不变")
    func corruptedPrivacySettingsFailClosed() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let damaged = Data("not-json".utf8)
        defaults.set(damaged, forKey: PrivacySettingsStore.defaultsKey)
        let privacy = PrivacySettingsStore(defaults: defaults)
        let rssSource = RSSSource(name: "RSS", url: "https://example.invalid/feed")
        var bookSource = BookSource(bookSourceUrl: "https://example.invalid/books", bookSourceName: "书源")
        bookSource.bookSourceGroup = "公开组"
        let book = ReadingBook(title: "书", author: "作者", contentFilename: "")

        #expect(privacy.storageCorrupted)
        #expect(privacy.isRSSSourceLocked(rssSource))
        #expect(privacy.rssPrivacySnapshot.isLocked(rssSource))
        #expect(privacy.isBookSourcePrivate(bookSource))
        #expect(privacy.isWorkHidden(title: book.title, author: book.author))
        #expect(privacy.isSearchQueryHidden("敏感查询"))
        #expect(privacy.bookPrivacySnapshot.isBookHidden(book, sourcesByID: [bookSource.id: bookSource]))
        #expect(privacy.bookPrivacySnapshot.effectivePrivateSourceURLs(in: [bookSource]) == [bookSource.bookSourceUrl])
        #expect(defaults.data(forKey: PrivacySettingsStore.defaultsKey) == damaged)
    }

    @Test("私密 RSS 源和私密分组从聚合列表、公开文件夹未读数、未读角标和全部文章中隐藏，但源内文章/收藏/进度保留")
    func privateRSSSourceAndGroupHiddenFromAggregatesButPreservedDirectly() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (defaults, suiteName) = makeDefaults()
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let privacy = PrivacySettingsStore(defaults: defaults)
        let rssStore = RSSStore(storageDirectory: directory, privacyStore: privacy)

        let publicSource = RSSSource(name: "科技新闻", url: "https://example.invalid/tech", sourceGroup: "科技")
        let privateInPublicFolder = RSSSource(name: "同分组私密源", url: "https://example.invalid/secret", sourceGroup: "科技")
        let privateGroupSource = RSSSource(name: "分组内私密源", url: "https://example.invalid/group-secret", sourceGroup: "私密区")

        rssStore.addSource(publicSource)
        rssStore.addSource(privateInPublicFolder)
        rssStore.addSource(privateGroupSource)

        let now = Date()
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "pub-1", title: "公开文章", link: "https://example.invalid/pub-1", pubDate: now, sourceId: publicSource.id)
        ], for: publicSource.id)
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "sec-1", title: "私密文章", link: "https://example.invalid/sec-1", pubDate: now, sourceId: privateInPublicFolder.id)
        ], for: privateInPublicFolder.id)
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "grp-1", title: "私密分组文章", link: "https://example.invalid/grp-1", pubDate: now, sourceId: privateGroupSource.id)
        ], for: privateGroupSource.id)

        // 收藏并保存媒体进度
        let secretArticle = try #require(rssStore.articles(for: privateInPublicFolder.id, scope: .feed).first)
        rssStore.toggleFavorite(articleId: secretArticle.id)
        rssStore.updateMediaProgress(articleID: secretArticle.id, attachmentKey: "video:0", position: 125.0, duration: 600.0)

        privacy.setRSSSourcePrivate(true, sourceIDs: [privateInPublicFolder.id])
        privacy.setRSSGroupPrivate(true, groupName: "私密区")
        let snapshot = privacy.rssPrivacySnapshot

        // 公开文件夹“科技”的未读数不得包含其中直接设为私密的源
        let techFolder = try #require(rssStore.folders.first { $0.name == "科技" })
        #expect(rssStore.unreadCount(for: techFolder, privacy: snapshot) == 1)

        // 聚合入口全部隐藏私密源和私密分组
        #expect(rssStore.allArticles(privacy: snapshot).map(\.title) == ["公开文章"])
        #expect(rssStore.articles(for: .today, privacy: snapshot).map(\.title) == ["公开文章"])
        #expect(rssStore.articles(for: .allUnread, privacy: snapshot).map(\.title) == ["公开文章"])
        #expect(rssStore.articles(for: .starred, privacy: snapshot).isEmpty)
        let timeline = await rssStore.timeline(for: .allUnread, privacy: snapshot)
        #expect(timeline.records.map(\.title) == ["公开文章"])
        #expect(rssStore.unreadCount(for: .allUnread, privacy: snapshot) == 1)
        #expect(rssStore.totalUnreadCount(privacy: snapshot) == 1)

        // 主动进入对应私密源仍可完整读取文章、收藏与媒体进度
        let direct = rssStore.articles(for: privateInPublicFolder.id, scope: .feed)
        #expect(direct.count == 1)
        #expect(direct.first?.title == "私密文章")
        #expect(direct.first?.isFavorite == true)
        #expect(rssStore.mediaProgress(articleID: secretArticle.id, attachmentKey: "video:0")?.position == 125.0)

        // 私密分组重命名后保持私密状态
        privacy.renameRSSGroup(from: "私密区", to: "隐藏区")
        #expect(!privacy.isRSSGroupPrivate("私密区"))
        #expect(privacy.isRSSGroupPrivate("隐藏区"))

        await privacy.flushPersistence()
        try await rssStore.flushPersistence()
    }

    @Test("未解锁的私密 RSS 源在统一刷新和活性检查中不触发网络请求")
    func lockedPrivateRSSSourceSkipsRefreshAndHealthCheckNetworkRequests() async throws {
        let host = "rss-locked-\(UUID().uuidString.lowercased()).invalid"
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (defaults, suiteName) = makeDefaults()
        let session = RSSPageFixtureProtocol.makeSession()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0"><channel><title>Feed</title>
        <item><title>A</title><link>https://\(host)/a</link></item>
        </channel></rss>
        """
        RSSPageFixtureProtocol.serve(host: host, sequences: [
            "/public.xml": [.init(body: Data(xml.utf8), contentType: "application/rss+xml")],
            "/secret.xml": [.init(body: Data(xml.utf8), contentType: "application/rss+xml")]
        ])

        let privacy = PrivacySettingsStore(defaults: defaults)
        let rssStore = RSSStore(storageDirectory: directory, privacyStore: privacy)
        let publicSource = RSSSource(name: "Public", url: "https://\(host)/public.xml")
        let secretSource = RSSSource(name: "Secret", url: "https://\(host)/secret.xml")
        rssStore.addSource(publicSource)
        rssStore.addSource(secretSource)

        defer {
            session.invalidateAndCancel()
            RSSPageFixtureProtocol.remove(host: host)
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: directory)
        }

        privacy.setRSSSourcePrivate(true, sourceIDs: [secretSource.id])
        privacy.requireBiometricsForPrivateContent = true
        privacy.lockPrivateContent()
        #expect(privacy.isRSSSourceLocked(secretSource))

        _ = await RSSFeedRefreshService.refreshAll(
            store: rssStore,
            privacy: privacy,
            makeFetcher: { RSSFetcher(session: session) },
            notify: { _, _ in }
        )

        let checker = RSSSourceHealthChecker()
        checker.start(sources: [secretSource], owner: rssStore, session: session, privacy: privacy)
        await checker.waitForCompletion()

        let requestedPaths = RSSPageFixtureProtocol.requests(host: host).compactMap { $0.url?.path }
        #expect(requestedPaths.contains("/public.xml"))
        #expect(!requestedPaths.contains("/secret.xml"))
        await privacy.flushPersistence()
        try await rssStore.flushPersistence()
    }

    @Test("私密书源与分组（含中文分号）从历史记录和最近阅读排除")
    func privateBookSourceAndGroupExcludedFromHistory() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privacy = PrivacySettingsStore(defaults: defaults)
        var secretSource = BookSource(
            bookSourceUrl: "https://secret.example.invalid",
            bookSourceName: "私密视频源"
        )
        secretSource.bookSourceGroup = "影音；私密"
        var normalSource = BookSource(
            bookSourceUrl: "https://normal.example.invalid",
            bookSourceName: "普通书源"
        )
        normalSource.bookSourceGroup = "文学"

        privacy.setBookSourcePrivate(true, sourceURLs: [secretSource.bookSourceUrl])
        #expect(privacy.isBookSourcePrivate(secretSource))
        #expect(!privacy.isBookSourcePrivate(normalSource))
        #expect(!privacy.shouldRecordReadingHistory(sourceURL: secretSource.bookSourceUrl, sourceGroup: secretSource.bookSourceGroup))
        #expect(privacy.shouldRecordReadingHistory(sourceURL: normalSource.bookSourceUrl, sourceGroup: normalSource.bookSourceGroup))

        // 取消单源私密，仅将分组设为私密：中文分号分隔的分组仍命中私密
        privacy.setBookSourcePrivate(false, sourceURLs: [secretSource.bookSourceUrl])
        #expect(!privacy.isBookSourcePrivate(secretSource))
        privacy.setBookSourceGroupPrivate(true, groupName: "私密")
        #expect(privacy.isBookSourcePrivate(secretSource))
        #expect(privacy.isBookSourceGroupPrivate("影音；私密"))

        // 先观看并留下记录，随后仅将分组设为私密：展开私密分组 URL 后该记录被隐藏
        let now = Date()
        let records = [
            OffShelfReadRecords.Record(
                title: "私密片",
                author: "A",
                coverUrl: "",
                lastRead: now,
                sourceKey: secretSource.bookSourceUrl,
                sourceGroup: secretSource.bookSourceGroup
            ),
            OffShelfReadRecords.Record(
                title: "普通片",
                author: "B",
                coverUrl: "",
                lastRead: now.addingTimeInterval(-10),
                sourceKey: normalSource.bookSourceUrl,
                sourceGroup: normalSource.bookSourceGroup
            )
        ]
        let snapshot = privacy.bookPrivacySnapshot
        let expandedURLs = snapshot.effectivePrivateSourceURLs(in: [secretSource, normalSource])
        let visible = RecentReadingSelection.entries(
            shelf: [],
            records: records,
            clearedAt: nil,
            excludedSourceKeys: expandedURLs,
            excludedSourceGroupKeys: snapshot.privateBookSourceGroupKeys
        )
        #expect(visible.map(\.title) == ["普通片"])

        // 持久重建仍保留私密配置
        privacy.setBookSourcePrivate(true, sourceURLs: [secretSource.bookSourceUrl])
        await privacy.flushPersistence()
        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(reloaded.isBookSourcePrivate(secretSource))
        #expect(reloaded.isBookSourceGroupPrivate("影音；私密"))
        secretSource.bookSourceGroup = "公开"
        #expect(reloaded.isBookSourcePrivate(secretSource))
    }

    @Test("探索页书源提供方对私密书源全部栏目返回 nil，且仅书源隐私变更递增同步版本")
    func privateBookSourceHiddenAcrossExploreHomeSectionsAndRevisionTracking() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privacy = PrivacySettingsStore(defaults: defaults)
        var source = BookSource(
            bookSourceUrl: "https://explore-secret.example.invalid",
            bookSourceName: "探索私密源"
        )
        source.bookSourceGroup = "小说；私密组"
        let categoryRef = ExploreCategoryReference(
            sourceURL: source.bookSourceUrl,
            title: "热门",
            url: "https://explore-secret.example.invalid/hot"
        )
        var latestSection = HomeSection(layout: .row, binding: .latest)
        latestSection.setLatestCategory(categoryRef, forSourceURL: source.bookSourceUrl)
        let categorySection = HomeSection(layout: .row, binding: .sourceCategories([categoryRef]))

        let provider = BookSourceProvider(source: source, firstPages: DiscoverFirstPages(), privacy: privacy)
        #expect(provider.loadPolicy(for: latestSection) == .serialPerSource)
        #expect(provider.loadPolicy(for: categorySection) == .serialPerSource)

        let revBeforeUnrelated = privacy.bookSourcePrivacyRevision
        privacy.recordSearchHistory = false
        #expect(privacy.bookSourcePrivacyRevision == revBeforeUnrelated)

        // 将其所在分组设为私密后，最新与来源分类栏目均立即不再提供，且同步版本递增
        privacy.setBookSourceGroupPrivate(true, groupName: "私密组")
        #expect(privacy.bookSourcePrivacyRevision > revBeforeUnrelated)
        #expect(provider.loadPolicy(for: latestSection) == nil)
        #expect(provider.loadPolicy(for: categorySection) == nil)
        await privacy.flushPersistence()
    }

    @Test("清除阅读与观看历史后探索页继续阅读不再展示旧打开书籍，但保留书架与进度")
    func clearingReadingHistoryHidesBooksFromExploreContinueReadingWhilePreservingProgress() async throws {
        let (defaults, suiteName) = makeDefaults()
        let shelfDir = FileManager.default.temporaryDirectory.appendingPathComponent("ShelfPrivacy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: shelfDir, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: shelfDir)
        }

        let privacy = PrivacySettingsStore(defaults: defaults)
        let bookStore = BookStore(metadataFileURL: shelfDir.appendingPathComponent("books_meta.json"))
        defer { bookStore.waitForQueuedWrites() }
        var book = ReadingBook(title: "测试书", author: "作者", source: "local_epub", contentFilename: "test.epub")
        book.currentPosition = 0.55
        book.lastOpenedDate = Date(timeIntervalSinceNow: -10)
        bookStore.saveReadingBook(book)

        let provider = ShelfProvider(store: bookStore, sources: { [] }, privacy: privacy)
        let before = await provider.continueReading(limit: 10)
        #expect(before.count == 1)

        privacy.clearReadingAndBrowseHistory(defaults: defaults, now: Date().addingTimeInterval(5))
        let after = await provider.continueReading(limit: 10)
        #expect(after.isEmpty)
        #expect(bookStore.books.contains { $0.id == book.id })
        #expect(bookStore.books.first { $0.id == book.id }?.currentPosition == 0.55)
        await privacy.flushPersistence()
    }
}
