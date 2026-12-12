import Foundation
import Testing
@testable import yuedu_app

@Suite("RSS 日期解析、展示与源内排序", .serialized)
@MainActor
struct RSSDateAndSortTests {
    private var fixedCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 8 * 3600)!
        return cal
    }

    private func makeDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 0, _ minute: Int = 0) -> Date {
        let comps = DateComponents(calendar: fixedCalendar, timeZone: fixedCalendar.timeZone,
                                   year: year, month: month, day: day, hour: hour, minute: minute)
        return comps.date!
    }

    @Test("混合文本日期可提取可信日期并保留原始展示文本")
    func mixedDateParsesAndPreservesRawDisplay() throws {
        let now = makeDate(2026, 11, 27, 16, 0)
        let raw = "📆2026-11-27  ⏱️3"
        let parsed = try #require(RSSDateParser.parse(raw, now: now, calendar: fixedCalendar))
        let comps = fixedCalendar.dateComponents([.year, .month, .day], from: parsed)
        #expect(comps.year == 2026 && comps.month == 11 && comps.day == 27)

        let display = RSSDateParser.displayText(pubDate: parsed, pubDateText: raw, fetchedAt: now,
                                                now: now, calendar: fixedCalendar, locale: Locale(identifier: "zh_Hant"))
        #expect(display == raw)
    }

    @Test("相对日期与中文日期可正常解析并按今天/昨天/今年/跨年格式化")
    func relativeAndPureDateFormatting() throws {
        let now = makeDate(2026, 11, 27, 16, 0)

        let yesterdayRaw = "昨天 14:30"
        let yesterday = try #require(RSSDateParser.parse(yesterdayRaw, now: now, calendar: fixedCalendar))
        let yComps = fixedCalendar.dateComponents([.year, .month, .day, .hour, .minute], from: yesterday)
        #expect(yComps.year == 2026 && yComps.month == 11 && yComps.day == 26 && yComps.hour == 14 && yComps.minute == 30)

        let threeHoursAgo = try #require(RSSDateParser.parse("3小时前", now: now, calendar: fixedCalendar))
        #expect(abs(threeHoursAgo.timeIntervalSince(makeDate(2026, 11, 27, 13, 0))) < 1)

        let todayDate = makeDate(2026, 11, 27, 9, 15)
        let todayText = RSSDateParser.displayText(pubDate: todayDate, pubDateText: "2026-11-27 09:15:00", fetchedAt: now,
                                                  now: now, calendar: fixedCalendar, locale: Locale(identifier: "zh_Hant"))
        #expect(todayText.contains("09:15"))

        let yesterdayText = RSSDateParser.displayText(pubDate: yesterday, pubDateText: yesterdayRaw, fetchedAt: now,
                                                      now: now, calendar: fixedCalendar, locale: Locale(identifier: "zh_Hant"))
        #expect(yesterdayText.contains("14:30"))

        let earlierThisYear = makeDate(2026, 5, 12, 10, 0)
        let sameYearText = RSSDateParser.displayText(pubDate: earlierThisYear, pubDateText: "2026-05-12", fetchedAt: now,
                                                     now: now, calendar: fixedCalendar, locale: Locale(identifier: "zh_Hant"))
        #expect(!sameYearText.contains("2026") && sameYearText.contains("5") && sameYearText.contains("12"))

        let lastYear = makeDate(2025, 12, 8, 10, 0)
        let crossYearText = RSSDateParser.displayText(pubDate: lastYear, pubDateText: "2025年12月8日", fetchedAt: now,
                                                      now: now, calendar: fixedCalendar, locale: Locale(identifier: "zh_Hant"))
        #expect(crossYearText.contains("2025") && crossYearText.contains("12") && crossYearText.contains("8"))

        let noDateText = RSSDateParser.displayText(pubDate: nil, pubDateText: nil, fetchedAt: makeDate(2026, 11, 20, 8, 0),
                                                   now: now, calendar: fixedCalendar, locale: Locale(identifier: "zh_Hant"))
        #expect(noDateText.contains("11") && noDateText.contains("20"))
    }

    @Test("规则源抓取保留 pubDateText 且可解析混合日期")
    func ruleScraperPreservesPubDateTextAndParsedDate() async throws {
        let host = "rss-date-\(UUID().uuidString.lowercased()).invalid"
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let session = RSSPageFixtureProtocol.makeSession()
        let json = #"{"items":[{"id":"1","title":"A","date":"2026-11-27 09:00:00","views":12}]}"#
        RSSPageFixtureProtocol.serve(host: host, sequences: [
            "/list": [.init(body: Data(json.utf8), contentType: "application/json")]
        ])
        defer {
            session.invalidateAndCancel()
            RSSPageFixtureProtocol.remove(host: host)
            try? FileManager.default.removeItem(at: directory)
        }
        let store = RSSStore(storageDirectory: directory)
        var source = RSSSource(name: "Rule Date Fixture", url: "https://\(host)/list")
        source.importedFromLegado = true
        source.ruleArticles = "$.items[*]"
        source.ruleTitle = "$.title"
        source.ruleLink = "/item/{{$.id}}"
        source.rulePubDate = "📆{{$.date## .*}}  ⏱️{{$.views}}"
        store.addSource(source)

        let page = try await LegadoRSSScraper.fetchListPage(source: source, owner: store, requestSession: session)
        let item = try #require(page.items.first)
        #expect(item.pubDate != nil)
        #expect(item.pubDateText == "📆2026-11-27  ⏱️12")
        try await store.flushPersistence()
    }

    @Test("源内排序按分页全部条目统一重排，无日期条目置于末尾并持久记忆")
    func sourceArticleSortingAcrossPagesAndPersistence() async throws {
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = RSSStore(storageDirectory: directory)

        var ruleSource = RSSSource(name: "Rule Source", url: "https://example.invalid/rule")
        ruleSource.ruleArticles = "$.items[*]"
        let feedSource = RSSSource(name: "Feed Source", url: "https://example.invalid/feed.xml")
        store.addSource(ruleSource)
        store.addSource(feedSource)

        #expect(ruleSource.effectiveArticleSortOrder == .sourceOrder)
        #expect(feedSource.effectiveArticleSortOrder == .newestFirst)

        let scope = RSSArticleScope.category(.init(name: "最新", url: "https://example.invalid/rule"))
        let d1 = makeDate(2026, 11, 20, 10, 0)
        let d2 = makeDate(2026, 11, 25, 10, 0)
        let d3 = makeDate(2026, 11, 22, 10, 0)

        let page1 = [
            RSSItem(id: "u1", title: "Undated 1", link: "https://example.invalid/u1", pubDate: nil, sourceId: ruleSource.id)
                .identified(sourceID: ruleSource.id, scope: scope),
            RSSItem(id: "a", title: "Oldest", link: "https://example.invalid/a", pubDate: d1, sourceId: ruleSource.id)
                .identified(sourceID: ruleSource.id, scope: scope)
        ]
        let page2 = [
            RSSItem(id: "b", title: "Newest", link: "https://example.invalid/b", pubDate: d2, sourceId: ruleSource.id)
                .identified(sourceID: ruleSource.id, scope: scope),
            RSSItem(id: "u2", title: "Undated 2", link: "https://example.invalid/u2", pubDate: nil, sourceId: ruleSource.id)
                .identified(sourceID: ruleSource.id, scope: scope),
            RSSItem(id: "c", title: "Middle", link: "https://example.invalid/c", pubDate: d3, sourceId: ruleSource.id)
                .identified(sourceID: ruleSource.id, scope: scope)
        ]

        _ = store.mergeFetchedItems(page1, for: ruleSource.id, scope: scope, append: false)
        _ = store.mergeFetchedItems(page2, for: ruleSource.id, scope: scope, append: true)

        #expect(store.articles(for: ruleSource.id, scope: scope, sortOrder: .sourceOrder).map(\.title) ==
                ["Undated 1", "Oldest", "Newest", "Undated 2", "Middle"])
        #expect(store.articles(for: ruleSource.id, scope: scope, sortOrder: .newestFirst).map(\.title) ==
                ["Newest", "Middle", "Oldest", "Undated 1", "Undated 2"])
        #expect(store.articles(for: ruleSource.id, scope: scope, sortOrder: .oldestFirst).map(\.title) ==
                ["Oldest", "Middle", "Newest", "Undated 1", "Undated 2"])

        let revBefore = store.runtimeRevision(for: ruleSource.id)
        store.setArticleSortOrder(.newestFirst, for: ruleSource.id)
        #expect(store.runtimeRevision(for: ruleSource.id) == revBefore)
        #expect(store.source(id: ruleSource.id)?.effectiveArticleSortOrder == .newestFirst)
        try await store.flushPersistence()

        let reloaded = RSSStore(storageDirectory: directory)
        #expect(reloaded.source(id: ruleSource.id)?.effectiveArticleSortOrder == .newestFirst)
    }

    @Test("源更新导入保留本地排序偏好")
    func importPreservesLocalSortOrder() async throws {
        var existing = RSSSource(name: "Feed", url: "https://example.invalid/feed")
        existing.articleSortOrder = .oldestFirst
        existing.ruleArticles = ".item"
        let snapshot = RSSImportService.Snapshot(revision: 1, sources: [existing], folders: [])
        let incomingJSON = Data(#"[{"sourceName":"Feed Updated","sourceUrl":"https://example.invalid/feed","ruleArticles":".item2"}]"#.utf8)
        let loaded = try await RSSImportService.load(.data(incomingJSON))
        let plan = try await RSSImportService.compare(loaded, with: snapshot)
        let row = try #require(plan.rows.first)
        #expect(row.disposition == .update)
        #expect(row.source?.articleSortOrder == .oldestFirst)
    }
}
