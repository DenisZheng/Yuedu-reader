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
    func temporaryPrivacyModeBehavior() {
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
        let relaunched = PrivacySettingsStore(defaults: defaults)
        #expect(!relaunched.isPrivacyModeActive)
    }

    @Test("历史记录与显示开关可持久保存并生效")
    func persistentHistorySwitches() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        store.recordSearchHistory = false
        store.recordReadingHistory = false
        store.showRecentSearches = false
        store.showRecentReading = false

        #expect(!store.shouldRecordSearchQuery("任意词"))
        #expect(!store.shouldRecordReadingHistory())

        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(!reloaded.recordSearchHistory)
        #expect(!reloaded.recordReadingHistory)
        #expect(!reloaded.showRecentSearches)
        #expect(!reloaded.showRecentReading)
    }

    @Test("清除搜索与阅读观看历史清理对应存储键")
    func clearHistoryClearsUserDefaultsKeys() {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        defaults.set(RecentSearchQueries(queries: ["A", "B"]).rawValue, forKey: RecentSearchQueries.storageKey)
        OffShelfReadRecords.record(title: "视频X", author: "作者", coverUrl: "", defaults: defaults)

        store.clearSearchHistory(defaults: defaults)
        #expect(defaults.object(forKey: RecentSearchQueries.storageKey) == nil)

        store.clearReadingAndBrowseHistory(defaults: defaults)
        #expect(defaults.object(forKey: OffShelfReadRecords.storageKey) == nil)
        #expect(defaults.double(forKey: RecentReadingSelection.clearedAtStorageKey) > 0)
    }
}
