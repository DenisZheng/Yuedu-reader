import Foundation
import Observation

/// 隐私与历史记录的持久化配置；所有新增字段带默认值，旧版数据可直接解码升级。
struct PrivacySettings: Codable, Equatable, Sendable {
    static let currentSchemaVersion = 1

    struct HiddenWork: Codable, Equatable, Identifiable, Sendable {
        var key: String
        var title: String
        var author: String
        var hiddenAt: Date
        var id: String { key }
    }

    var schemaVersion: Int = currentSchemaVersion
    var recordSearchHistory: Bool = true
    var recordReadingHistory: Bool = true
    var showRecentSearches: Bool = true
    var showRecentReading: Bool = true
    var hiddenWorks: [HiddenWork] = []
    var hiddenSearchQueries: [String] = []
    var dismissedRecentReadingAt: [String: Date] = [:]
    var privateRSSSourceIDs: [String] = []
    var privateRSSGroups: [String] = []
    var privateBookSourceURLs: [String] = []
    var privateBookSourceGroups: [String] = []
    var requireBiometricsForPrivateContent: Bool = false
    var hideAppPreviewInBackground: Bool = true

    init() {}

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case recordSearchHistory
        case recordReadingHistory
        case showRecentSearches
        case showRecentReading
        case hiddenWorks
        case hiddenSearchQueries
        case dismissedRecentReadingAt
        case privateRSSSourceIDs
        case privateRSSGroups
        case privateBookSourceURLs
        case privateBookSourceGroups
        case requireBiometricsForPrivateContent
        case hideAppPreviewInBackground
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? Self.currentSchemaVersion
        recordSearchHistory = try c.decodeIfPresent(Bool.self, forKey: .recordSearchHistory) ?? true
        recordReadingHistory = try c.decodeIfPresent(Bool.self, forKey: .recordReadingHistory) ?? true
        showRecentSearches = try c.decodeIfPresent(Bool.self, forKey: .showRecentSearches) ?? true
        showRecentReading = try c.decodeIfPresent(Bool.self, forKey: .showRecentReading) ?? true
        hiddenWorks = try c.decodeIfPresent([HiddenWork].self, forKey: .hiddenWorks) ?? []
        hiddenSearchQueries = try c.decodeIfPresent([String].self, forKey: .hiddenSearchQueries) ?? []
        dismissedRecentReadingAt = try c.decodeIfPresent([String: Date].self, forKey: .dismissedRecentReadingAt) ?? [:]
        privateRSSSourceIDs = try c.decodeIfPresent([String].self, forKey: .privateRSSSourceIDs) ?? []
        privateRSSGroups = try c.decodeIfPresent([String].self, forKey: .privateRSSGroups) ?? []
        privateBookSourceURLs = try c.decodeIfPresent([String].self, forKey: .privateBookSourceURLs) ?? []
        privateBookSourceGroups = try c.decodeIfPresent([String].self, forKey: .privateBookSourceGroups) ?? []
        requireBiometricsForPrivateContent = try c.decodeIfPresent(Bool.self, forKey: .requireBiometricsForPrivateContent) ?? false
        hideAppPreviewInBackground = try c.decodeIfPresent(Bool.self, forKey: .hideAppPreviewInBackground) ?? true
    }
}

/// 隐私、隐藏项与私密源唯一状态 owner。
@MainActor
@Observable
final class PrivacySettingsStore {
    static let shared = PrivacySettingsStore()
    static let defaultsKey = "yd_privacy_settings_v1"

    private(set) var settings: PrivacySettings
    /// 任何配置或会话隐私状态变化均递增，供列表/探索页轻量响应。
    private(set) var revision: UInt64 = 0

    /// 临时隐私模式仅限当前会话，不落盘。
    var isPrivacyModeActive: Bool = false {
        didSet {
            guard isPrivacyModeActive != oldValue else { return }
            revision &+= 1
        }
    }

    /// 生物识别解锁状态仅限当前前台会话；切到后台或重新开启保护后立即锁定。
    private(set) var isPrivateContentUnlocked: Bool = false

    /// 临时隐私模式下打开过的作品键，不写入历史也不出现在继续阅读/最近阅读，直到非隐私模式再打开。
    private(set) var privacyModeHiddenWorkKeys: Set<String> = []

    // O(1) 派生索引，仅在单一写入点重建，不形成第二份持久数据。
    private(set) var hiddenWorkKeySet: Set<String> = []
    private(set) var hiddenSearchQueryKeySet: Set<String> = []
    private(set) var privateRSSSourceIDSet: Set<String> = []
    private(set) var privateRSSGroupKeySet: Set<String> = []
    private(set) var privateBookSourceURLSet: Set<String> = []
    private(set) var privateBookSourceGroupKeySet: Set<String> = []

    private let defaults: UserDefaults
    private let storageKey: String

    init(defaults: UserDefaults = .standard, storageKey: String = PrivacySettingsStore.defaultsKey) {
        self.defaults = defaults
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey) {
            do {
                self.settings = try JSONDecoder().decode(PrivacySettings.self, from: data)
            } catch {
                AppLogger.error("隐私设置读取失败，回退默认值", error: error)
                self.settings = PrivacySettings()
            }
        } else {
            self.settings = PrivacySettings()
        }
        rebuildIndexes()
    }

    // MARK: - Canonical Keys

    nonisolated static func canonicalWorkKey(title: String, author: String) -> String {
        OffShelfReadRecords.bookKey(title: title, author: author)
    }

    nonisolated static func canonicalQueryKey(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    nonisolated static func canonicalGroupKey(_ group: String?) -> String? {
        guard let trimmed = group?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed.folding(options: [.caseInsensitive, .widthInsensitive], locale: nil)
    }

    // MARK: - History Switches & Privacy Mode

    var recordSearchHistory: Bool {
        get { settings.recordSearchHistory }
        set { edit { $0.recordSearchHistory = newValue } }
    }

    var recordReadingHistory: Bool {
        get { settings.recordReadingHistory }
        set { edit { $0.recordReadingHistory = newValue } }
    }

    var showRecentSearches: Bool {
        get { settings.showRecentSearches }
        set { edit { $0.showRecentSearches = newValue } }
    }

    var showRecentReading: Bool {
        get { settings.showRecentReading }
        set { edit { $0.showRecentReading = newValue } }
    }

    var requireBiometricsForPrivateContent: Bool {
        get { settings.requireBiometricsForPrivateContent }
        set {
            edit { $0.requireBiometricsForPrivateContent = newValue }
            if !newValue { isPrivateContentUnlocked = false }
        }
    }

    var hideAppPreviewInBackground: Bool {
        get { settings.hideAppPreviewInBackground }
        set { edit { $0.hideAppPreviewInBackground = newValue } }
    }

    func shouldRecordSearchQuery(_ query: String) -> Bool {
        guard settings.recordSearchHistory, !isPrivacyModeActive else { return false }
        let key = Self.canonicalQueryKey(query)
        guard !key.isEmpty else { return false }
        return !hiddenSearchQueryKeySet.contains(key)
    }

    func shouldRecordReadingHistory(sourceURL: String? = nil, sourceGroup: String? = nil,
                                    title: String? = nil, author: String? = nil) -> Bool {
        guard settings.recordReadingHistory, !isPrivacyModeActive else { return false }
        if let title, let author, isWorkHidden(title: title, author: author) { return false }
        if isBookSourcePrivate(url: sourceURL, group: sourceGroup) { return false }
        return true
    }

    func noteWorkOpened(title: String, author: String) {
        let key = Self.canonicalWorkKey(title: title, author: author)
        if isPrivacyModeActive {
            if privacyModeHiddenWorkKeys.insert(key).inserted {
                revision &+= 1
            }
        } else if privacyModeHiddenWorkKeys.remove(key) != nil {
            revision &+= 1
        }
    }

    // MARK: - Biometric Session State

    var needsUnlockForPrivateContent: Bool {
        settings.requireBiometricsForPrivateContent && !isPrivateContentUnlocked
    }

    func markPrivateContentUnlocked() {
        guard !isPrivateContentUnlocked else { return }
        isPrivateContentUnlocked = true
        revision &+= 1
    }

    func lockPrivateContent() {
        guard isPrivateContentUnlocked else { return }
        isPrivateContentUnlocked = false
        revision &+= 1
    }

    // MARK: - Permanent Hiding & Single-item Dismissal

    func isWorkHidden(title: String, author: String) -> Bool {
        let key = Self.canonicalWorkKey(title: title, author: author)
        return hiddenWorkKeySet.contains(key) || privacyModeHiddenWorkKeys.contains(key)
    }

    func isWorkHidden(_ book: ReadingBook, bookSources: BookSourceStore = .shared) -> Bool {
        if isWorkHidden(title: book.title, author: book.author) { return true }
        if isBookFromPrivateSource(book, bookSources: bookSources) { return true }
        return false
    }

    func isBookFromPrivateSource(_ book: ReadingBook, bookSources: BookSourceStore = .shared) -> Bool {
        if !privateBookSourceURLSet.isEmpty || !privateBookSourceGroupKeySet.isEmpty {
            if !book.source.isEmpty, privateBookSourceURLSet.contains(book.source) {
                return true
            }
            if let sourceID = book.bookSourceId,
               let source = bookSources.source(id: sourceID),
               isBookSourcePrivate(source) {
                return true
            }
        }
        return false
    }

    func hideWork(title: String, author: String, at date: Date = Date()) {
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty else { return }
        let key = Self.canonicalWorkKey(title: trimmedTitle, author: author)
        guard !hiddenWorkKeySet.contains(key) else { return }
        edit {
            $0.hiddenWorks.insert(.init(key: key, title: trimmedTitle, author: author, hiddenAt: date), at: 0)
        }
    }

    func unhideWork(key: String) {
        guard hiddenWorkKeySet.contains(key) else { return }
        edit { $0.hiddenWorks.removeAll { $0.key == key } }
    }

    func dismissRecentWork(title: String, author: String, at date: Date = Date()) {
        let key = Self.canonicalWorkKey(title: title, author: author)
        edit { $0.dismissedRecentReadingAt[key] = date }
    }

    func isSearchQueryHidden(_ query: String) -> Bool {
        let key = Self.canonicalQueryKey(query)
        return !key.isEmpty && hiddenSearchQueryKeySet.contains(key)
    }

    func hideSearchQuery(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.canonicalQueryKey(trimmed)
        guard !key.isEmpty, !hiddenSearchQueryKeySet.contains(key) else { return }
        edit { $0.hiddenSearchQueries.insert(trimmed, at: 0) }
    }

    func unhideSearchQuery(_ query: String) {
        let key = Self.canonicalQueryKey(query)
        guard hiddenSearchQueryKeySet.contains(key) else { return }
        edit {
            $0.hiddenSearchQueries.removeAll { Self.canonicalQueryKey($0) == key }
        }
    }

    // MARK: - Private RSS Sources & Groups

    func isRSSSourceDirectlyPrivate(_ sourceID: String) -> Bool {
        privateRSSSourceIDSet.contains(sourceID)
    }

    func isRSSGroupPrivate(_ groupName: String?) -> Bool {
        guard let key = Self.canonicalGroupKey(groupName) else { return false }
        return privateRSSGroupKeySet.contains(key)
    }

    func isRSSSourcePrivate(_ source: RSSSource) -> Bool {
        privateRSSSourceIDSet.contains(source.id) || isRSSGroupPrivate(source.sourceGroup)
    }

    func isRSSSourcePrivate(id: String, groupName: String?) -> Bool {
        privateRSSSourceIDSet.contains(id) || isRSSGroupPrivate(groupName)
    }

    func setRSSSourcePrivate(_ isPrivate: Bool, sourceIDs: [String]) {
        guard !sourceIDs.isEmpty else { return }
        let targets = Set(sourceIDs)
        edit {
            var set = Set($0.privateRSSSourceIDs)
            if isPrivate { set.formUnion(targets) } else { set.subtract(targets) }
            $0.privateRSSSourceIDs = set.sorted()
        }
    }

    func setRSSGroupPrivate(_ isPrivate: Bool, groupName: String) {
        guard let key = Self.canonicalGroupKey(groupName) else { return }
        let trimmed = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        edit {
            $0.privateRSSGroups.removeAll { Self.canonicalGroupKey($0) == key }
            if isPrivate { $0.privateRSSGroups.append(trimmed) }
            $0.privateRSSGroups.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
    }

    func renameRSSGroup(from oldName: String, to newName: String) {
        guard let oldKey = Self.canonicalGroupKey(oldName),
              privateRSSGroupKeySet.contains(oldKey) else { return }
        setRSSGroupPrivate(false, groupName: oldName)
        setRSSGroupPrivate(true, groupName: newName)
    }

    // MARK: - Private Book Sources & Groups

    func isBookSourceDirectlyPrivate(_ sourceURL: String) -> Bool {
        privateBookSourceURLSet.contains(sourceURL)
    }

    func isBookSourceGroupPrivate(_ groupRaw: String?) -> Bool {
        guard let groupRaw, !groupRaw.isEmpty, !privateBookSourceGroupKeySet.isEmpty else { return false }
        let groups = groupRaw.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "，" })
        return groups.contains { part in
            guard let key = Self.canonicalGroupKey(String(part)) else { return false }
            return privateBookSourceGroupKeySet.contains(key)
        }
    }

    func isBookSourcePrivate(_ source: BookSource) -> Bool {
        privateBookSourceURLSet.contains(source.bookSourceUrl) || isBookSourceGroupPrivate(source.bookSourceGroup)
    }

    func isBookSourcePrivate(url: String?, group: String?) -> Bool {
        if let url, !url.isEmpty, privateBookSourceURLSet.contains(url) { return true }
        return isBookSourceGroupPrivate(group)
    }

    func setBookSourcePrivate(_ isPrivate: Bool, sourceURLs: [String]) {
        guard !sourceURLs.isEmpty else { return }
        let targets = Set(sourceURLs)
        edit {
            var set = Set($0.privateBookSourceURLs)
            if isPrivate { set.formUnion(targets) } else { set.subtract(targets) }
            $0.privateBookSourceURLs = set.sorted()
        }
    }

    func setBookSourceGroupPrivate(_ isPrivate: Bool, groupName: String) {
        guard let key = Self.canonicalGroupKey(groupName) else { return }
        let trimmed = groupName.trimmingCharacters(in: .whitespacesAndNewlines)
        edit {
            $0.privateBookSourceGroups.removeAll { Self.canonicalGroupKey($0) == key }
            if isPrivate { $0.privateBookSourceGroups.append(trimmed) }
            $0.privateBookSourceGroups.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
    }

    // MARK: - Counts & Bulk Data Clearing

    var privateSourcesCount: Int {
        settings.privateRSSSourceIDs.count + settings.privateBookSourceURLs.count
    }

    var privateGroupsCount: Int {
        settings.privateRSSGroups.count + settings.privateBookSourceGroups.count
    }

    /// 导出当前私密 RSS 源与分组快照供后台计算线程读取，避免跨线程访问主线程状态。
    struct RSSPrivacySnapshot: Sendable, Equatable {
        let privateSourceIDs: Set<String>
        let privateGroupKeys: Set<String>

        static let empty = Self(privateSourceIDs: [], privateGroupKeys: [])

        func isPrivate(_ source: RSSSource) -> Bool {
            if privateSourceIDs.contains(source.id) { return true }
            if let key = PrivacySettingsStore.canonicalGroupKey(source.sourceGroup) {
                return privateGroupKeys.contains(key)
            }
            return false
        }
    }

    var rssPrivacySnapshot: RSSPrivacySnapshot {
        RSSPrivacySnapshot(privateSourceIDs: privateRSSSourceIDSet, privateGroupKeys: privateRSSGroupKeySet)
    }

    func clearSearchHistory(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: RecentSearchQueries.storageKey)
        revision &+= 1
    }

    func clearReadingAndBrowseHistory(defaults: UserDefaults = .standard) {
        defaults.set(Date().timeIntervalSinceReferenceDate, forKey: RecentReadingSelection.clearedAtStorageKey)
        OffShelfReadRecords.clear(defaults: defaults)
        BrowseHistoryStore.shared.clear()
        revision &+= 1
    }

    // MARK: - Internal Mutation

    private func edit(_ update: (inout PrivacySettings) -> Void) {
        var next = settings
        update(&next)
        guard next != settings else { return }
        settings = next
        rebuildIndexes()
        persist()
        revision &+= 1
    }

    private func rebuildIndexes() {
        hiddenWorkKeySet = Set(settings.hiddenWorks.map(\.key))
        hiddenSearchQueryKeySet = Set(settings.hiddenSearchQueries.map(Self.canonicalQueryKey))
        privateRSSSourceIDSet = Set(settings.privateRSSSourceIDs)
        privateRSSGroupKeySet = Set(settings.privateRSSGroups.compactMap(Self.canonicalGroupKey))
        privateBookSourceURLSet = Set(settings.privateBookSourceURLs)
        privateBookSourceGroupKeySet = Set(settings.privateBookSourceGroups.compactMap(Self.canonicalGroupKey))
    }

    private func persist() {
        do {
            let data = try JSONEncoder().encode(settings)
            defaults.set(data, forKey: storageKey)
        } catch {
            AppLogger.error("隐私设置保存失败", error: error)
        }
    }
}
