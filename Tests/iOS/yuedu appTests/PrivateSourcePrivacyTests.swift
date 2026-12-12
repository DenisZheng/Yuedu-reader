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

    @Test("私密 RSS 源和私密分组从聚合列表、未读角标和全部文章中隐藏，但源内文章/收藏/进度保留")
    func privateRSSSourceAndGroupHiddenFromAggregatesButPreservedDirectly() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let (defaults, suiteName) = makeDefaults()
        defer {
            try? FileManager.default.removeItem(at: directory)
            defaults.removePersistentDomain(forName: suiteName)
        }

        let rssStore = RSSStore(storageDirectory: directory)
        let privacy = PrivacySettingsStore(defaults: defaults)

        let publicSource = RSSSource(name: "科技新闻", url: "https://example.invalid/tech", sourceGroup: "科技")
        let privateSource = RSSSource(name: "私密源", url: "https://example.invalid/secret", sourceGroup: "普通")
        let privateGroupSource = RSSSource(name: "分组内私密源", url: "https://example.invalid/group-secret", sourceGroup: "私密区")

        rssStore.addSource(publicSource)
        rssStore.addSource(privateSource)
        rssStore.addSource(privateGroupSource)

        let now = Date()
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "pub-1", title: "公开文章", link: "https://example.invalid/pub-1", pubDate: now, sourceId: publicSource.id)
        ], for: publicSource.id)
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "sec-1", title: "私密文章", link: "https://example.invalid/sec-1", pubDate: now, sourceId: privateSource.id)
        ], for: privateSource.id)
        _ = rssStore.mergeFetchedItems([
            RSSItem(id: "grp-1", title: "私密分组文章", link: "https://example.invalid/grp-1", pubDate: now, sourceId: privateGroupSource.id)
        ], for: privateGroupSource.id)

        // 收藏并保存媒体进度
        let secretArticle = try #require(rssStore.articles(for: privateSource.id, scope: .feed).first)
        rssStore.toggleFavorite(articleId: secretArticle.id)
        rssStore.updateMediaProgress(articleID: secretArticle.id, attachmentKey: "video:0", position: 125.0, duration: 600.0)

        privacy.setRSSSourcePrivate(true, sourceIDs: [privateSource.id])
        privacy.setRSSGroupPrivate(true, groupName: "私密区")
        let snapshot = privacy.rssPrivacySnapshot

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
        let direct = rssStore.articles(for: privateSource.id, scope: .feed)
        #expect(direct.count == 1)
        #expect(direct.first?.title == "私密文章")
        #expect(direct.first?.isFavorite == true)
        #expect(rssStore.mediaProgress(articleID: secretArticle.id, attachmentKey: "video:0")?.position == 125.0)

        // 私密分组重命名后保持私密状态
        privacy.renameRSSGroup(from: "私密区", to: "隐藏区")
        #expect(!privacy.isRSSGroupPrivate("私密区"))
        #expect(privacy.isRSSGroupPrivate("隐藏区"))

        try await rssStore.flushPersistence()
    }

    @Test("私密书源与分组被排除在历史记录和最近阅读之外")
    func privateBookSourceAndGroupExcludedFromHistory() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privacy = PrivacySettingsStore(defaults: defaults)
        var secretSource = BookSource(
            bookSourceUrl: "https://secret.example.invalid",
            bookSourceName: "私密视频源"
        )
        secretSource.bookSourceGroup = "影音,私密"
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

        // 取消单源私密，但将分组设为私密，仍应判定为私密
        privacy.setBookSourcePrivate(false, sourceURLs: [secretSource.bookSourceUrl])
        #expect(!privacy.isBookSourcePrivate(secretSource))
        privacy.setBookSourceGroupPrivate(true, groupName: "私密")
        #expect(privacy.isBookSourcePrivate(secretSource))

        // 搜索最近阅读排除私密源记录
        let now = Date()
        let records = [
            OffShelfReadRecords.Record(title: "私密片", author: "A", coverUrl: "", lastRead: now, sourceKey: secretSource.bookSourceUrl),
            OffShelfReadRecords.Record(title: "普通片", author: "B", coverUrl: "", lastRead: now.addingTimeInterval(-10), sourceKey: normalSource.bookSourceUrl)
        ]
        privacy.setBookSourcePrivate(true, sourceURLs: [secretSource.bookSourceUrl])
        let visible = RecentReadingSelection.entries(
            shelf: [],
            records: records,
            clearedAt: nil,
            excludedSourceKeys: privacy.privateBookSourceURLSet
        )
        #expect(visible.map(\.title) == ["普通片"])

        // 持久重建仍保留私密配置
        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(reloaded.isBookSourcePrivate(secretSource))
        #expect(reloaded.isBookSourceGroupPrivate("影音,私密"))
        secretSource.bookSourceGroup = "公开"
        #expect(reloaded.isBookSourcePrivate(secretSource))
    }
}
