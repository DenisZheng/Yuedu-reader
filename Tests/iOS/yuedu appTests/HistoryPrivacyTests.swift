import Foundation
import Testing
@testable import yuedu_app

@Suite("搜索与阅读历史单条移除与永久隐藏", .serialized)
@MainActor
struct HistoryPrivacyTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "yuedu.test.privacy.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("搜索词支持单条移除与永久隐藏，隐藏后不再记录和显示")
    func searchQuerySingleRemoveAndPermanentHide() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        var recents = RecentSearchQueries().recording("三體").recording("紅樓夢").recording("SecretTerm")

        // 单条移除（忽略大小写与全半角）
        recents = recents.removing("ｓｅｃｒｅｔｔｅｒｍ")
        #expect(recents.queries == ["紅樓夢", "三體"])

        // 永久隐藏后不再显示也不再记录
        store.hideSearchQuery("紅樓夢")
        #expect(store.isSearchQueryHidden("紅樓夢"))
        #expect(!store.shouldRecordSearchQuery("紅樓夢"))
        #expect(recents.visibleQueries(hiding: store.hiddenSearchQueryKeySet) == ["三體"])
        await store.flushPersistence()

        // 重建 store 后持久保持隐藏
        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(reloaded.isSearchQueryHidden("紅樓夢"))
        #expect(!reloaded.shouldRecordSearchQuery("紅樓夢"))

        // 取消隐藏后恢复可记录
        reloaded.unhideSearchQuery("紅樓夢")
        #expect(reloaded.shouldRecordSearchQuery("紅樓夢"))
        await reloaded.flushPersistence()
    }

    @Test("最近阅读单条移除在下次打开后恢复，永久隐藏在再次打开后仍不显示")
    func recentReadingSingleDismissVsPermanentHide() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        let t1 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let t2 = t1.addingTimeInterval(60)
        let t3 = t1.addingTimeInterval(120)

        var bookA = ReadingBook(title: "作品A", author: "作者A", contentFilename: "a.epub")
        bookA.lastOpenedDate = t1
        bookA.currentPosition = 0.45

        var bookB = ReadingBook(title: "作品B", author: "作者B", contentFilename: "b.epub")
        bookB.lastOpenedDate = t1

        // 作品A单条移除（t2）
        store.dismissRecentWork(title: bookA.title, author: bookA.author, at: t2)
        let afterDismiss = RecentReadingSelection.entries(
            shelf: [bookA, bookB],
            records: [],
            clearedAt: nil,
            hiddenWorkKeys: store.hiddenWorkKeySet,
            dismissedAt: store.settings.dismissedRecentReadingAt
        )
        #expect(afterDismiss.map(\.title) == ["作品B"])

        // 作品A再次打开（t3 > t2）后重新出现
        bookA.lastOpenedDate = t3
        let afterReopen = RecentReadingSelection.entries(
            shelf: [bookA, bookB],
            records: [],
            clearedAt: nil,
            hiddenWorkKeys: store.hiddenWorkKeySet,
            dismissedAt: store.settings.dismissedRecentReadingAt
        )
        #expect(afterReopen.map(\.title) == ["作品A", "作品B"])

        // 作品B永久隐藏后，即使再次打开（t3）也不出现，但书架对象和进度保留
        store.hideWork(title: bookB.title, author: bookB.author, at: t2)
        bookB.lastOpenedDate = t3
        bookB.currentPosition = 0.72
        let afterPermanentHide = RecentReadingSelection.entries(
            shelf: [bookA, bookB],
            records: [],
            clearedAt: nil,
            hiddenWorkKeys: store.hiddenWorkKeySet,
            dismissedAt: store.settings.dismissedRecentReadingAt
        )
        #expect(afterPermanentHide.map(\.title) == ["作品A"])
        #expect(bookB.currentPosition == 0.72)
        await store.flushPersistence()
    }

    @Test("未入书架记录支持单条删除与永久隐藏")
    func offShelfRecordSingleRemove() {
        let t1 = Date(timeIntervalSinceReferenceDate: 800_000_000)
        var offShelf = OffShelfReadRecords()
        offShelf = offShelf.recording(.init(title: "视频1", author: "A", coverUrl: "", lastRead: t1))
        offShelf = offShelf.recording(.init(title: "视频2", author: "B", coverUrl: "", lastRead: t1.addingTimeInterval(10)))
        let after = offShelf.removing(title: "视频1", author: "A")
        #expect(after.records.map(\.title) == ["视频2"])
    }

    @Test("隐私设置旧版空对象可无损解码并保持安全默认值")
    func privacySettingsBackwardCompatibleDecode() throws {
        let decoded = try JSONDecoder().decode(PrivacySettings.self, from: Data("{}".utf8))
        #expect(decoded.schemaVersion == PrivacySettings.currentSchemaVersion)
        #expect(decoded.recordSearchHistory == true)
        #expect(decoded.recordReadingHistory == true)
        #expect(decoded.showRecentSearches == true)
        #expect(decoded.showRecentReading == true)
        #expect(decoded.requireBiometricsForPrivateContent == false)
        #expect(decoded.hideAppPreviewInBackground == true)
    }

    @Test("隐藏作品同时从 AI 推荐输入与已有缓存推荐结果中过滤")
    func hiddenWorksExcludedFromAIRecommendationsPromptAndCache() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let privacy = PrivacySettingsStore(defaults: defaults)
        let now = Date()

        var publicBook = ReadingBook(title: "公开小说", author: "作者A", contentFilename: "a.epub")
        publicBook.lastOpenedDate = now
        var hiddenBook = ReadingBook(title: "隐藏小说", author: "作者B", contentFilename: "b.epub")
        hiddenBook.lastOpenedDate = now.addingTimeInterval(10)

        privacy.hideWork(title: "隐藏小说", author: "作者B")

        let recentForAI = await AIRecommendationService.recentlyRead([publicBook, hiddenBook], privacy: privacy)
        #expect(recentForAI.map(\.title) == ["公开小说"])

        let list = AIRecommendationList(
            entries: [
                .init(work: .init(title: "隐藏小说", author: "作者B", reason: "理由1")),
                .init(work: .init(title: "公开推荐", author: "作者C", reason: "理由2"))
            ],
            generatedAt: now,
            service: "Test",
            model: "test-model"
        )
        let visibleEntries = AIRecommendationProvider.entries(from: list, privacy: privacy)
        #expect(visibleEntries.count == 1)
        if case .item(_, let summary, _) = visibleEntries.first {
            #expect(summary.title == "公开推荐")
        } else {
            Issue.record("expected item entry")
        }
        let reasons = AIRecommendationProvider.reasons(from: list, privacy: privacy)
        #expect(reasons.count == 1)
        await privacy.flushPersistence()
    }
}
