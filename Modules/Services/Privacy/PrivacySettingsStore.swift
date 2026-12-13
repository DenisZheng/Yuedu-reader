import Foundation
import Observation
import os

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
    var readingHistoryClearedAt: Date? = nil
    var privateRSSSourceIDs: [String] = []
    var privateRSSGroups: [String] = []
    var privateBookSourceURLs: [String] = []
    var privateBookSourceGroups: [String] = []
    var requireBiometricsForPrivateContent: Bool = false
    var hideAppPreviewInBackground: Bool = true

    init() {}

    /// 存储损坏时进入最小暴露保护态：停止新增记录、隐藏最近列表、开启认证与后台遮罩。
    static var protectedFallback: Self {
        var state = Self()
        state.recordSearchHistory = false
        state.recordReadingHistory = false
        state.showRecentSearches = false
        state.showRecentReading = false
        state.requireBiometricsForPrivateContent = true
        state.hideAppPreviewInBackground = true
        return state
    }

    private enum CodingKeys: String, CodingKey {
        case schemaVersion
        case recordSearchHistory
        case recordReadingHistory
        case showRecentSearches
        case showRecentReading
        case hiddenWorks
        case hiddenSearchQueries
        case dismissedRecentReadingAt
        case readingHistoryClearedAt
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
        readingHistoryClearedAt = try c.decodeIfPresent(Date.self, forKey: .readingHistoryClearedAt)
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

    private final class DefaultsBox: @unchecked Sendable {
        let value: UserDefaults
        init(_ value: UserDefaults) { self.value = value }
    }

    private nonisolated static let persistQueue = DispatchQueue(label: "com.yuedu.privacy.persist", qos: .utility)

    private(set) var settings: PrivacySettings
    /// 原持久化数据无法解码时为 true：保留原始字节不被覆盖，并进入最小暴露保护态直到用户确认重设。
    private(set) var storageCorrupted: Bool = false
    /// 任何配置或会话隐私状态变化均递增，供列表/探索页轻量响应。
    private(set) var revision: UInt64 = 0
    /// 仅私密书源或私密书源分组变化时递增，驱动探索页重建 provider 列表。
    private(set) var bookSourcePrivacyRevision: UInt64 = 0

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

    // O(1) 派生索引，仅按变更字段增量维护，不形成第二份持久数据。
    private(set) var hiddenWorkKeySet: Set<String> = []
    private(set) var hiddenSearchQueryKeySet: Set<String> = []
    private(set) var privateRSSSourceIDSet: Set<String> = []
    private(set) var privateRSSGroupKeySet: Set<String> = []
    private(set) var privateBookSourceURLSet: Set<String> = []
    private(set) var privateBookSourceGroupKeySet: Set<String> = []

    @ObservationIgnored private let defaultsBox: DefaultsBox
    @ObservationIgnored private let storageKey: String
    @ObservationIgnored private nonisolated let pendingWrite = OSAllocatedUnfairLock<PrivacySettings?>(initialState: nil)

    private var defaults: UserDefaults { defaultsBox.value }

    init(defaults: UserDefaults = .standard, storageKey: String = PrivacySettingsStore.defaultsKey) {
        self.defaultsBox = DefaultsBox(defaults)
        self.storageKey = storageKey
        if let data = defaults.data(forKey: storageKey) {
            do {
                self.settings = try SourcePerfTrace.span("privacy.load", "bytes=\(data.count)") {
                    try JSONDecoder().decode(PrivacySettings.self, from: data)
                }
            } catch {
                let failure = error as NSError
                AppLogger.error(
                    "隐私设置读取失败，已进入受保护状态并保留原始数据",
                    context: ["domain": failure.domain, "code": failure.code]
                )
                self.settings = .protectedFallback
                self.storageCorrupted = true
            }
        } else {
            self.settings = PrivacySettings()
        }
        rebuildAllIndexes()
    }

    // MARK: - Canonical Keys & Group Splitting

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

    /// 复用书源统一的分组分隔规则（含中英文逗号与分号）。
    nonisolated static func splitBookSourceGroups(_ raw: String) -> [String] {
        BookSourceCheckMarks.groups(in: raw)
    }

    nonisolated static func matchesPrivateBookSourceGroup(_ groupRaw: String?, privateGroupKeys: Set<String>) -> Bool {
        guard let groupRaw, !groupRaw.isEmpty, !privateGroupKeys.isEmpty else { return false }
        return splitBookSourceGroups(groupRaw).contains { part in
            guard let key = canonicalGroupKey(part) else { return false }
            return privateGroupKeys.contains(key)
        }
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
            guard !storageCorrupted else { return }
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

    // MARK: - Biometric Session State & Authorized Protection Changes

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

    /// 启用或关闭生物识别保护均需实际完成验证；取消或失败保持原状态。
    func setBiometricLockEnabled(
        _ enabled: Bool,
        auth: BiometricPrivacyAuth = .shared
    ) async -> BiometricPrivacyAuth.Outcome {
        guard !storageCorrupted else { return .cancelled }
        if enabled {
            let outcome = await auth.authenticate(
                reason: localized("驗證以啟用私密內容鎖定"),
                privacyStore: self
            )
            if outcome == .authenticated {
                requireBiometricsForPrivateContent = true
            }
            return outcome
        } else if needsUnlockForPrivateContent {
            let outcome = await auth.authenticate(
                reason: localized("驗證以關閉私密內容鎖定"),
                privacyStore: self
            )
            if outcome == .authenticated {
                requireBiometricsForPrivateContent = false
            }
            return outcome
        } else {
            requireBiometricsForPrivateContent = false
            return .authenticated
        }
    }

    /// 解除任何私密保护前统一校验：已锁定时必须先通过生物识别或设备密码。
    func authorizeUnprotectIfNeeded(
        reason: String = localized("驗證以更改私密設定"),
        auth: BiometricPrivacyAuth = .shared
    ) async -> BiometricPrivacyAuth.Outcome {
        guard needsUnlockForPrivateContent else { return .authenticated }
        return await auth.authenticate(reason: reason, privacyStore: self)
    }

    /// 损坏存储仅在用户明确确认（且锁定时先完成认证）后重置，绝不静默覆盖原始字节。
    @discardableResult
    func resetCorruptedStorage(auth: BiometricPrivacyAuth = .shared) async -> BiometricPrivacyAuth.Outcome {
        let outcome = await authorizeUnprotectIfNeeded(auth: auth)
        guard outcome == .authenticated else { return outcome }
        storageCorrupted = false
        settings = PrivacySettings()
        isPrivateContentUnlocked = false
        rebuildAllIndexes()
        bookSourcePrivacyRevision &+= 1
        revision &+= 1
        schedulePersist(settings)
        return .authenticated
    }

    // MARK: - Permanent Hiding & Single-item Dismissal

    func isWorkHidden(title: String, author: String) -> Bool {
        guard !storageCorrupted else { return true }
        let key = Self.canonicalWorkKey(title: title, author: author)
        return hiddenWorkKeySet.contains(key) || privacyModeHiddenWorkKeys.contains(key)
    }

    func resolvedBookSourceIdentity(
        for book: ReadingBook,
        bookSources: BookSourceStore = .shared
    ) -> (url: String?, group: String?) {
        if let sourceID = book.bookSourceId, let source = bookSources.source(id: sourceID) {
            return (source.bookSourceUrl, source.bookSourceGroup)
        }
        let fallbackURL = (book.isOnline && book.source != "local" && !book.source.isEmpty) ? book.source : nil
        return (fallbackURL, nil)
    }

    func isWorkHidden(_ book: ReadingBook, bookSources: BookSourceStore = .shared) -> Bool {
        if isWorkHidden(title: book.title, author: book.author) { return true }
        if isBookFromPrivateSource(book, bookSources: bookSources) { return true }
        return false
    }

    func isBookClearedFromReadingHistory(_ book: ReadingBook) -> Bool {
        guard let clearedAt = settings.readingHistoryClearedAt, let opened = book.lastOpenedDate else {
            return false
        }
        return opened <= clearedAt
    }

    func isBookFromPrivateSource(_ book: ReadingBook, bookSources: BookSourceStore = .shared) -> Bool {
        guard !storageCorrupted else { return true }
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
        guard !storageCorrupted else { return true }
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
        storageCorrupted || privateRSSSourceIDSet.contains(sourceID)
    }

    func isRSSGroupPrivate(_ groupName: String?) -> Bool {
        if storageCorrupted { return true }
        guard let key = Self.canonicalGroupKey(groupName) else { return false }
        return privateRSSGroupKeySet.contains(key)
    }

    func isRSSSourcePrivate(_ source: RSSSource) -> Bool {
        storageCorrupted || privateRSSSourceIDSet.contains(source.id) || isRSSGroupPrivate(source.sourceGroup)
    }

    func isRSSSourcePrivate(id: String, groupName: String?) -> Bool {
        storageCorrupted || privateRSSSourceIDSet.contains(id) || isRSSGroupPrivate(groupName)
    }

    func isRSSSourceLocked(_ source: RSSSource) -> Bool {
        isRSSSourcePrivate(source) && needsUnlockForPrivateContent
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

    private func unprotectAuthorization(
        isSettingPrivate: Bool,
        auth: BiometricPrivacyAuth
    ) async -> BiometricPrivacyAuth.Outcome? {
        guard !isSettingPrivate else { return nil }
        let outcome = await authorizeUnprotectIfNeeded(auth: auth)
        return outcome == .authenticated ? nil : outcome
    }

    /// 统一 RSS 源私密切换用例：解除保护前先鉴权，应用后同步清理通知或更新角标。
    @discardableResult
    func applyRSSSourcesPrivate(
        _ isPrivate: Bool,
        sourceIDs: [String],
        store: RSSStore,
        auth: BiometricPrivacyAuth = .shared
    ) async -> BiometricPrivacyAuth.Outcome {
        guard !sourceIDs.isEmpty else { return .authenticated }
        if let outcome = await unprotectAuthorization(isSettingPrivate: isPrivate, auth: auth) { return outcome }
        setRSSSourcePrivate(isPrivate, sourceIDs: sourceIDs)
        if isPrivate {
            store.pruneDeliveredNotifications(for: sourceIDs)
        } else {
            store.refreshNotificationBadge()
        }
        return .authenticated
    }

    /// 统一 RSS 分组私密切换用例：解除保护前先鉴权，应用后同步清理通知或更新角标。
    @discardableResult
    func applyRSSGroupPrivate(
        _ isPrivate: Bool,
        groupName: String,
        store: RSSStore,
        auth: BiometricPrivacyAuth = .shared
    ) async -> BiometricPrivacyAuth.Outcome {
        if let outcome = await unprotectAuthorization(isSettingPrivate: isPrivate, auth: auth) { return outcome }
        setRSSGroupPrivate(isPrivate, groupName: groupName)
        if isPrivate {
            store.pruneDeliveredNotifications(forGroupNamed: groupName)
        } else {
            store.refreshNotificationBadge()
        }
        return .authenticated
    }

    func renameRSSGroup(from oldName: String, to newName: String) {
        guard let oldKey = Self.canonicalGroupKey(oldName),
              privateRSSGroupKeySet.contains(oldKey),
              let newKey = Self.canonicalGroupKey(newName) else { return }
        let trimmedNew = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        edit {
            $0.privateRSSGroups.removeAll {
                let k = Self.canonicalGroupKey($0)
                return k == oldKey || k == newKey
            }
            $0.privateRSSGroups.append(trimmedNew)
            $0.privateRSSGroups.sort { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
    }

    // MARK: - Private Book Sources & Groups

    func isBookSourceDirectlyPrivate(_ sourceURL: String) -> Bool {
        storageCorrupted || privateBookSourceURLSet.contains(sourceURL)
    }

    func isBookSourceGroupPrivate(_ groupRaw: String?) -> Bool {
        storageCorrupted || Self.matchesPrivateBookSourceGroup(groupRaw, privateGroupKeys: privateBookSourceGroupKeySet)
    }

    func isBookSourcePrivate(_ source: BookSource) -> Bool {
        storageCorrupted || privateBookSourceURLSet.contains(source.bookSourceUrl) || isBookSourceGroupPrivate(source.bookSourceGroup)
    }

    func isBookSourcePrivate(url: String?, group: String?) -> Bool {
        if storageCorrupted { return true }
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

    @discardableResult
    func applyBookSourcesPrivate(
        _ isPrivate: Bool,
        sourceURLs: [String],
        auth: BiometricPrivacyAuth = .shared
    ) async -> BiometricPrivacyAuth.Outcome {
        guard !sourceURLs.isEmpty else { return .authenticated }
        if let outcome = await unprotectAuthorization(isSettingPrivate: isPrivate, auth: auth) { return outcome }
        setBookSourcePrivate(isPrivate, sourceURLs: sourceURLs)
        return .authenticated
    }

    @discardableResult
    func applyBookSourceGroupPrivate(
        _ isPrivate: Bool,
        groupName: String,
        auth: BiometricPrivacyAuth = .shared
    ) async -> BiometricPrivacyAuth.Outcome {
        if let outcome = await unprotectAuthorization(isSettingPrivate: isPrivate, auth: auth) { return outcome }
        setBookSourceGroupPrivate(isPrivate, groupName: groupName)
        return .authenticated
    }

    // MARK: - Counts & Snapshots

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
        let needsUnlock: Bool
        let storageCorrupted: Bool

        init(privateSourceIDs: Set<String>, privateGroupKeys: Set<String>, needsUnlock: Bool = false,
             storageCorrupted: Bool = false) {
            self.privateSourceIDs = privateSourceIDs
            self.privateGroupKeys = privateGroupKeys
            self.needsUnlock = needsUnlock
            self.storageCorrupted = storageCorrupted
        }

        static let empty = Self(privateSourceIDs: [], privateGroupKeys: [], needsUnlock: false)

        func isGroupPrivate(_ groupName: String?) -> Bool {
            if storageCorrupted { return true }
            guard let key = PrivacySettingsStore.canonicalGroupKey(groupName) else { return false }
            return privateGroupKeys.contains(key)
        }

        func isPrivate(_ source: RSSSource) -> Bool {
            storageCorrupted || privateSourceIDs.contains(source.id) || isGroupPrivate(source.sourceGroup)
        }

        func isLocked(_ source: RSSSource) -> Bool {
            needsUnlock && isPrivate(source)
        }
    }

    var rssPrivacySnapshot: RSSPrivacySnapshot {
        RSSPrivacySnapshot(
            privateSourceIDs: privateRSSSourceIDSet,
            privateGroupKeys: privateRSSGroupKeySet,
            needsUnlock: needsUnlockForPrivateContent,
            storageCorrupted: storageCorrupted
        )
    }

    /// 导出当前书籍/历史隐私快照供后台派生任务读取，不在主线程遍历书库或书源。
    struct BookPrivacySnapshot: Sendable, Equatable {
        let hiddenWorkKeys: Set<String>
        let dismissedRecentReadingAt: [String: Date]
        let privateBookSourceURLs: Set<String>
        let privateBookSourceGroupKeys: Set<String>
        let readingHistoryClearedAt: Date?
        let storageCorrupted: Bool

        static let empty = Self(
            hiddenWorkKeys: [],
            dismissedRecentReadingAt: [:],
            privateBookSourceURLs: [],
            privateBookSourceGroupKeys: [],
            readingHistoryClearedAt: nil,
            storageCorrupted: false
        )

        func isWorkHidden(title: String, author: String) -> Bool {
            storageCorrupted || hiddenWorkKeys.contains(PrivacySettingsStore.canonicalWorkKey(title: title, author: author))
        }

        func isBookSourcePrivate(_ source: BookSource) -> Bool {
            if storageCorrupted || privateBookSourceURLs.contains(source.bookSourceUrl) { return true }
            return PrivacySettingsStore.matchesPrivateBookSourceGroup(
                source.bookSourceGroup,
                privateGroupKeys: privateBookSourceGroupKeys
            )
        }

        func isBookHidden(_ book: ReadingBook, sourcesByID: [UUID: BookSource]) -> Bool {
            if storageCorrupted || isWorkHidden(title: book.title, author: book.author) { return true }
            if !privateBookSourceURLs.isEmpty, !book.source.isEmpty, privateBookSourceURLs.contains(book.source) {
                return true
            }
            if let sourceID = book.bookSourceId, let source = sourcesByID[sourceID], isBookSourcePrivate(source) {
                return true
            }
            return false
        }

        func isBookClearedFromReadingHistory(_ book: ReadingBook) -> Bool {
            guard let readingHistoryClearedAt, let opened = book.lastOpenedDate else { return false }
            return opened <= readingHistoryClearedAt
        }

        func effectivePrivateSourceURLs(in sources: [BookSource]) -> Set<String> {
            if storageCorrupted {
                return Set(sources.lazy.map(\.bookSourceUrl).filter { !$0.isEmpty })
            }
            var urls = privateBookSourceURLs
            guard !privateBookSourceGroupKeys.isEmpty else { return urls }
            for source in sources where isBookSourcePrivate(source) {
                urls.insert(source.bookSourceUrl)
            }
            return urls
        }
    }

    var bookPrivacySnapshot: BookPrivacySnapshot {
        BookPrivacySnapshot(
            hiddenWorkKeys: hiddenWorkKeySet.union(privacyModeHiddenWorkKeys),
            dismissedRecentReadingAt: settings.dismissedRecentReadingAt,
            privateBookSourceURLs: privateBookSourceURLSet,
            privateBookSourceGroupKeys: privateBookSourceGroupKeySet,
            readingHistoryClearedAt: settings.readingHistoryClearedAt,
            storageCorrupted: storageCorrupted
        )
    }

    // MARK: - Bulk Data Clearing

    func clearSearchHistory(defaults overrideDefaults: UserDefaults? = nil) async {
        let target = DefaultsBox(overrideDefaults ?? defaults)
        let searchKey = RecentSearchQueries.storageKey
        let prefix = RecentSearchQueries.readerBookHistoryKeyPrefix
        await Task.detached(priority: .utility) {
            let defaults = target.value
            let bookKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }
            SourcePerfTrace.span("privacy.search-history.clear", "main=\(Thread.isMainThread) keys=\(bookKeys.count + 1)") {
                defaults.removeObject(forKey: searchKey)
                for key in bookKeys {
                    defaults.removeObject(forKey: key)
                }
            }
        }.value
        revision &+= 1
    }

    func clearReadingAndBrowseHistory(
        defaults overrideDefaults: UserDefaults? = nil,
        browseHistory: BrowseHistoryStore? = nil,
        now: Date = Date()
    ) {
        let target = overrideDefaults ?? defaults
        target.set(now.timeIntervalSinceReferenceDate, forKey: RecentReadingSelection.clearedAtStorageKey)
        OffShelfReadRecords.clear(defaults: target)
        if let browseHistory {
            browseHistory.clear()
        } else if target === UserDefaults.standard {
            BrowseHistoryStore.shared.clear()
        } else {
            target.removeObject(forKey: BrowseHistoryStore.storageKey)
        }
        if !storageCorrupted {
            edit { $0.readingHistoryClearedAt = now }
        } else {
            revision &+= 1
        }
    }

    // MARK: - Persistence Flushing

    /// 退到后台或失活前保持系统后台任务，等待后台串行队列落盘完成。
    func flushPendingWrites() {
        let hold = BackgroundTaskHold(name: "privacy.persist")
        Self.persistQueue.async { hold.release() }
    }

    /// 供异步测试等待已排队的隐私设置写入完成，不阻塞主线程。
    nonisolated func flushPersistence() async {
        await withCheckedContinuation { continuation in
            Self.persistQueue.async { continuation.resume() }
        }
    }

    // MARK: - Internal Mutation

    private func edit(_ update: (inout PrivacySettings) -> Void) {
        guard !storageCorrupted else { return }
        let previous = settings
        var next = previous
        update(&next)
        guard next != previous else { return }
        settings = next
        updateIndexes(from: previous, to: next)
        if previous.privateBookSourceURLs != next.privateBookSourceURLs
            || previous.privateBookSourceGroups != next.privateBookSourceGroups {
            bookSourcePrivacyRevision &+= 1
        }
        schedulePersist(next)
        revision &+= 1
    }

    private func rebuildAllIndexes() {
        hiddenWorkKeySet = Set(settings.hiddenWorks.map(\.key))
        hiddenSearchQueryKeySet = Set(settings.hiddenSearchQueries.map(Self.canonicalQueryKey))
        privateRSSSourceIDSet = Set(settings.privateRSSSourceIDs)
        privateRSSGroupKeySet = Set(settings.privateRSSGroups.compactMap(Self.canonicalGroupKey))
        privateBookSourceURLSet = Set(settings.privateBookSourceURLs)
        privateBookSourceGroupKeySet = Set(settings.privateBookSourceGroups.compactMap(Self.canonicalGroupKey))
    }

    private func updateIndexes(from previous: PrivacySettings, to next: PrivacySettings) {
        if previous.hiddenWorks != next.hiddenWorks {
            hiddenWorkKeySet = Set(next.hiddenWorks.map(\.key))
        }
        if previous.hiddenSearchQueries != next.hiddenSearchQueries {
            hiddenSearchQueryKeySet = Set(next.hiddenSearchQueries.map(Self.canonicalQueryKey))
        }
        if previous.privateRSSSourceIDs != next.privateRSSSourceIDs {
            privateRSSSourceIDSet = Set(next.privateRSSSourceIDs)
        }
        if previous.privateRSSGroups != next.privateRSSGroups {
            privateRSSGroupKeySet = Set(next.privateRSSGroups.compactMap(Self.canonicalGroupKey))
        }
        if previous.privateBookSourceURLs != next.privateBookSourceURLs {
            privateBookSourceURLSet = Set(next.privateBookSourceURLs)
        }
        if previous.privateBookSourceGroups != next.privateBookSourceGroups {
            privateBookSourceGroupKeySet = Set(next.privateBookSourceGroups.compactMap(Self.canonicalGroupKey))
        }
    }

    private func schedulePersist(_ snapshot: PrivacySettings) {
        let shouldEnqueue = pendingWrite.withLock { current -> Bool in
            let wasNil = current == nil
            current = snapshot
            return wasNil
        }
        guard shouldEnqueue else { return }
        let box = defaultsBox
        let key = storageKey
        let pending = pendingWrite
        Self.persistQueue.async {
            guard let latest = pending.withLock({ value -> PrivacySettings? in
                defer { value = nil }
                return value
            }) else { return }
            SourcePerfTrace.span("privacy.persist", "main=\(Thread.isMainThread)") {
                do {
                    let data = try JSONEncoder().encode(latest)
                    box.value.set(data, forKey: key)
                } catch {
                    let failure = error as NSError
                    AppLogger.error(
                        "隐私设置保存失败",
                        context: ["domain": failure.domain, "code": failure.code]
                    )
                }
            }
        }
    }
}
