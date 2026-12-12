import SwiftUI

/// 設定 → 隱私與歷史紀錄：統一管理隱私模式、歷史開關、私密來源/分組、已隱藏項與資料清除。
struct PrivacySettingsView: View {
    @Bindable private var privacy = PrivacySettingsStore.shared
    @State private var confirmClearSearch = false
    @State private var confirmClearReading = false
    @State private var authErrorMessage: String?

    var body: some View {
        let _ = privacy.revision
        Form {
            Section {
                Toggle(isOn: $privacy.isPrivacyModeActive) {
                    SettingsRowLabel(localized("隱私模式"), systemImage: "eye.slash.circle")
                }
                .accessibilityIdentifier("privacy.mode.toggle")
            } footer: {
                Text(localized("隱私模式開啟期間，不記錄新搜尋詞與瀏覽歷史，也不將本次瀏覽加入最近閱讀、繼續閱讀或推薦；進度與主動收藏仍會保留。"))
                    .dsSectionFooter()
            }
            .interfaceSectionSurface()

            Section {
                Toggle(isOn: $privacy.recordSearchHistory) {
                    SettingsRowLabel(localized("記錄搜尋歷史"), systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("privacy.recordSearchHistory")

                Toggle(isOn: $privacy.recordReadingHistory) {
                    SettingsRowLabel(localized("記錄閱讀與觀看歷史"), systemImage: "clock")
                }
                .accessibilityIdentifier("privacy.recordReadingHistory")

                Toggle(isOn: $privacy.showRecentSearches) {
                    SettingsRowLabel(localized("顯示最近搜尋"), systemImage: "text.magnifyingglass")
                }
                .accessibilityIdentifier("privacy.showRecentSearches")

                Toggle(isOn: $privacy.showRecentReading) {
                    SettingsRowLabel(localized("顯示最近閱讀"), systemImage: "book.closed")
                }
                .accessibilityIdentifier("privacy.showRecentReading")
            } header: {
                Text(localized("歷史紀錄"))
                    .foregroundStyle(DSColor.textSecondary)
            }
            .interfaceSectionSurface()

            Section {
                NavigationLink {
                    PrivateSourcesManageView()
                } label: {
                    SettingsValueLabel(
                        title: localized("私密來源"),
                        systemImage: "lock.fill",
                        value: "\(privacy.privateSourcesCount)"
                    )
                }
                .accessibilityIdentifier("privacy.privateSources")

                NavigationLink {
                    PrivateGroupsManageView()
                } label: {
                    SettingsValueLabel(
                        title: localized("私密分組"),
                        systemImage: "folder.fill",
                        value: "\(privacy.privateGroupsCount)"
                    )
                }
                .accessibilityIdentifier("privacy.privateGroups")

                NavigationLink {
                    HiddenWorksManageView()
                } label: {
                    SettingsValueLabel(
                        title: localized("已隱藏作品"),
                        systemImage: "eye.slash",
                        value: "\(privacy.settings.hiddenWorks.count)"
                    )
                }
                .accessibilityIdentifier("privacy.hiddenWorks")

                NavigationLink {
                    HiddenSearchQueriesManageView()
                } label: {
                    SettingsValueLabel(
                        title: localized("已隱藏搜尋詞"),
                        systemImage: "magnifyingglass.circle",
                        value: "\(privacy.settings.hiddenSearchQueries.count)"
                    )
                }
                .accessibilityIdentifier("privacy.hiddenQueries")
            } header: {
                Text(localized("私密內容"))
                    .foregroundStyle(DSColor.textSecondary)
            }
            .interfaceSectionSurface()

            Section {
                Toggle(isOn: Binding(
                    get: { privacy.requireBiometricsForPrivateContent },
                    set: { next in toggleBiometricLock(next) }
                )) {
                    SettingsRowLabel(localized("訪問私密內容需要 Face ID / 密碼"), systemImage: "faceid")
                }
                .accessibilityIdentifier("privacy.requireBiometrics")

                Toggle(isOn: $privacy.hideAppPreviewInBackground) {
                    SettingsRowLabel(localized("切到背景時隱藏頁面預覽"), systemImage: "rectangle.on.rectangle.slash")
                }
                .accessibilityIdentifier("privacy.hideBackgroundPreview")
            } header: {
                Text(localized("隱私保護"))
                    .foregroundStyle(DSColor.textSecondary)
            } footer: {
                Text(localized("切換應用程式或進入背景時模糊畫面，避免多工預覽露出目前內容。"))
                    .dsSectionFooter()
            }
            .interfaceSectionSurface()

            Section {
                Button(role: .destructive) {
                    confirmClearSearch = true
                } label: {
                    SettingsRowLabel(localized("清除搜尋歷史"), systemImage: "trash", role: .destructive)
                }
                .accessibilityIdentifier("privacy.clearSearchHistory")
                .confirmationDialog(
                    localized("要清除所有搜尋歷史嗎？"),
                    isPresented: $confirmClearSearch,
                    titleVisibility: .visible
                ) {
                    Button(localized("清除"), role: .destructive) {
                        privacy.clearSearchHistory()
                    }
                    Button(localized("取消"), role: .cancel) {}
                }

                Button(role: .destructive) {
                    confirmClearReading = true
                } label: {
                    SettingsRowLabel(localized("清除閱讀與觀看歷史"), systemImage: "trash", role: .destructive)
                }
                .accessibilityIdentifier("privacy.clearReadingHistory")
                .confirmationDialog(
                    localized("要清除所有閱讀、觀看與瀏覽歷史嗎？"),
                    isPresented: $confirmClearReading,
                    titleVisibility: .visible
                ) {
                    Button(localized("清除"), role: .destructive) {
                        privacy.clearReadingAndBrowseHistory()
                    }
                    Button(localized("取消"), role: .cancel) {}
                } message: {
                    Text(localized("此操作不會刪除書架書籍、已儲存的閱讀與播放進度或收藏。"))
                }
            } header: {
                Text(localized("資料管理"))
                    .foregroundStyle(DSColor.textSecondary)
            }
            .interfaceSectionSurface()
        }
        .softScrollEdges()
        .themedAppSurface(for: .settings)
        .navigationTitle(localized("隱私與歷史紀錄"))
        .toolbarTitleDisplayMode(.inline)
        .alert(localized("驗證未通過"), isPresented: Binding(
            get: { authErrorMessage != nil },
            set: { if !$0 { authErrorMessage = nil } }
        )) {
            Button(localized("確認"), role: .cancel) { authErrorMessage = nil }
        } message: {
            Text(authErrorMessage ?? "")
        }
    }

    private func toggleBiometricLock(_ enabled: Bool) {
        if enabled {
            guard BiometricPrivacyAuth.shared.canAuthenticate else {
                authErrorMessage = localized("此裝置尚未設定 Face ID、Touch ID 或解鎖密碼。")
                return
            }
            privacy.requireBiometricsForPrivateContent = true
            privacy.markPrivateContentUnlocked()
        } else if privacy.needsUnlockForPrivateContent {
            Task {
                let outcome = await BiometricPrivacyAuth.shared.authenticate(
                    reason: localized("驗證以關閉私密內容鎖定"),
                    privacyStore: privacy
                )
                switch outcome {
                case .authenticated:
                    privacy.requireBiometricsForPrivateContent = false
                case .cancelled:
                    break
                case .unavailable(let message), .failed(let message):
                    authErrorMessage = message
                }
            }
        } else {
            privacy.requireBiometricsForPrivateContent = false
        }
    }
}

// MARK: - 私密來源

private struct PrivateSourcesManageView: View {
    private let privacy = PrivacySettingsStore.shared
    @ObservedObject private var rssStore = RSSStore.shared
    @State private var query = ""
    @State private var isLoading = true
    @State private var rssRows: [RSSSourceRow] = []
    @State private var bookRows: [BookSourceRow] = []
    @State private var hasMoreBookSources = false

    private struct RSSSourceRow: Identifiable, Sendable {
        let id: String
        let name: String
        let group: String?
    }

    private struct BookSourceRow: Identifiable, Sendable {
        let id: String
        let name: String
        let group: String
    }

    private struct FilterKey: Equatable {
        let query: String
        let rssRevision: UInt64
        let privacyRevision: UInt64
    }

    var body: some View {
        let key = FilterKey(query: query, rssRevision: rssStore.configurationRevision, privacyRevision: privacy.revision)
        PrivateContentLockGate(isLocked: privacy.needsUnlockForPrivateContent) {
            Group {
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rssRows.isEmpty && bookRows.isEmpty {
                    ContentUnavailableView(localized("目前沒有可設定的來源"), systemImage: "lock.fill")
                } else {
                    Form {
                        if !rssRows.isEmpty {
                            Section {
                                ForEach(rssRows) { item in
                                    Toggle(isOn: Binding(
                                        get: { privacy.isRSSSourceDirectlyPrivate(item.id) },
                                        set: { isPrivate in
                                            privacy.setRSSSourcePrivate(isPrivate, sourceIDs: [item.id])
                                            if isPrivate {
                                                rssStore.pruneDeliveredNotifications(for: [item.id])
                                            } else {
                                                RSSNotificationManager.shared.updateBadge(unreadCount: rssStore.totalUnreadCount())
                                            }
                                        }
                                    )) {
                                        VStack(alignment: .leading, spacing: DSSpacing.xs) {
                                            Text(item.name).foregroundStyle(DSColor.textPrimary)
                                            if let group = item.group, !group.isEmpty {
                                                Text(group)
                                                    .font(DSFont.caption)
                                                    .foregroundStyle(DSColor.textSecondary)
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text(localized("訂閱源")).foregroundStyle(DSColor.textSecondary)
                            }
                            .interfaceSectionSurface()
                        }

                        if !bookRows.isEmpty {
                            Section {
                                ForEach(bookRows) { item in
                                    Toggle(isOn: Binding(
                                        get: { privacy.isBookSourceDirectlyPrivate(item.id) },
                                        set: { privacy.setBookSourcePrivate($0, sourceURLs: [item.id]) }
                                    )) {
                                        VStack(alignment: .leading, spacing: DSSpacing.xs) {
                                            Text(item.name).foregroundStyle(DSColor.textPrimary)
                                            if !item.group.isEmpty {
                                                Text(item.group)
                                                    .font(DSFont.caption)
                                                    .foregroundStyle(DSColor.textSecondary)
                                            }
                                        }
                                    }
                                }
                            } header: {
                                Text(localized("來源配置")).foregroundStyle(DSColor.textSecondary)
                            } footer: {
                                if hasMoreBookSources {
                                    Text(localized("搜尋來源")).dsSectionFooter()
                                }
                            }
                            .interfaceSectionSurface()
                        }
                    }
                    .softScrollEdges()
                }
            }
        }
        .themedAppSurface(for: .settings)
        .navigationTitle(localized("私密來源"))
        .toolbarTitleDisplayMode(.inline)
        .searchable(text: $query, prompt: localized("搜尋來源"))
        .task(id: key) {
            await rssStore.waitUntilLoaded()
            await BookSourceStore.shared.waitUntilLoaded()
            let rssSnapshot = rssStore.sources.map { RSSSourceRow(id: $0.id, name: $0.name, group: $0.sourceGroup) }
            let bookSnapshot = BookSourceStore.shared.sources.map {
                BookSourceRow(id: $0.bookSourceUrl,
                              name: $0.bookSourceName.isEmpty ? $0.bookSourceUrl : $0.bookSourceName,
                              group: $0.bookSourceGroup)
            }
            let privateRSS = privacy.privateRSSSourceIDSet
            let privateBook = privacy.privateBookSourceURLSet
            let term = key.query
            let computed = await Self.filter(rss: rssSnapshot, books: bookSnapshot,
                                             privateRSS: privateRSS, privateBook: privateBook, query: term)
            guard !Task.isCancelled else { return }
            rssRows = computed.rss
            bookRows = computed.books
            hasMoreBookSources = computed.hasMoreBooks
            isLoading = false
        }
    }

    /// 离主线程过滤并排序，避免上万书源打开页面时卡顿主线程。
    nonisolated private static func filter(
        rss: [RSSSourceRow],
        books: [BookSourceRow],
        privateRSS: Set<String>,
        privateBook: Set<String>,
        query: String
    ) async -> (rss: [RSSSourceRow], books: [BookSourceRow], hasMoreBooks: Bool) {
        SourcePerfTrace.span("privacy.privateSources.filter", "main=\(Thread.isMainThread) rss=\(rss.count) books=\(books.count)") {
            let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
            let filteredRSS = rss.filter { item in
                trimmed.isEmpty
                    || item.name.localizedCaseInsensitiveContains(trimmed)
                    || (item.group?.localizedCaseInsensitiveContains(trimmed) ?? false)
            }.sorted { lhs, rhs in
                let lp = privateRSS.contains(lhs.id)
                let rp = privateRSS.contains(rhs.id)
                if lp != rp { return lp }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }

            let matchingBooks = books.filter { item in
                trimmed.isEmpty
                    || item.name.localizedCaseInsensitiveContains(trimmed)
                    || item.group.localizedCaseInsensitiveContains(trimmed)
            }.sorted { lhs, rhs in
                let lp = privateBook.contains(lhs.id)
                let rp = privateBook.contains(rhs.id)
                if lp != rp { return lp }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            let cap = 100
            let cappedBooks = Array(matchingBooks.prefix(cap))
            return (filteredRSS, cappedBooks, matchingBooks.count > cap)
        }
    }
}

// MARK: - 私密分組

private struct PrivateGroupsManageView: View {
    private let privacy = PrivacySettingsStore.shared
    @ObservedObject private var rssStore = RSSStore.shared
    @State private var isLoading = true
    @State private var rssGroups: [String] = []
    @State private var bookGroups: [String] = []

    var body: some View {
        let _ = privacy.revision
        PrivateContentLockGate(isLocked: privacy.needsUnlockForPrivateContent) {
            Group {
                if isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rssGroups.isEmpty && bookGroups.isEmpty {
                    ContentUnavailableView(localized("目前沒有可設定的分組"), systemImage: "folder.fill")
                } else {
                    Form {
                        if !rssGroups.isEmpty {
                            Section {
                                ForEach(rssGroups, id: \.self) { group in
                                    Toggle(group, isOn: Binding(
                                        get: { privacy.isRSSGroupPrivate(group) },
                                        set: { isPrivate in
                                            privacy.setRSSGroupPrivate(isPrivate, groupName: group)
                                            if isPrivate {
                                                let ids = rssStore.sources.filter {
                                                    PrivacySettingsStore.canonicalGroupKey($0.sourceGroup) == PrivacySettingsStore.canonicalGroupKey(group)
                                                }.map(\.id)
                                                rssStore.pruneDeliveredNotifications(for: ids)
                                            } else {
                                                RSSNotificationManager.shared.updateBadge(unreadCount: rssStore.totalUnreadCount())
                                            }
                                        }
                                    ))
                                }
                            } header: {
                                Text(localized("訂閱源")).foregroundStyle(DSColor.textSecondary)
                            }
                            .interfaceSectionSurface()
                        }

                        if !bookGroups.isEmpty {
                            Section {
                                ForEach(bookGroups, id: \.self) { group in
                                    Toggle(group, isOn: Binding(
                                        get: { privacy.isBookSourceGroupPrivate(group) },
                                        set: { privacy.setBookSourceGroupPrivate($0, groupName: group) }
                                    ))
                                }
                            } header: {
                                Text(localized("來源配置")).foregroundStyle(DSColor.textSecondary)
                            }
                            .interfaceSectionSurface()
                        }
                    }
                    .softScrollEdges()
                }
            }
        }
        .themedAppSurface(for: .settings)
        .navigationTitle(localized("私密分組"))
        .toolbarTitleDisplayMode(.inline)
        .task(id: privacy.revision) {
            await rssStore.waitUntilLoaded()
            await BookSourceStore.shared.waitUntilLoaded()
            let folderNames = rssStore.orderedFolders().map(\.name)
            let savedRSSGroups = privacy.settings.privateRSSGroups
            let sourceGroupStrings = BookSourceStore.shared.sources.map(\.bookSourceGroup)
            let savedBookGroups = privacy.settings.privateBookSourceGroups
            let result = await Self.collectGroups(rssFolders: folderNames, savedRSS: savedRSSGroups,
                                                  bookGroupStrings: sourceGroupStrings, savedBook: savedBookGroups)
            guard !Task.isCancelled else { return }
            rssGroups = result.rss
            bookGroups = result.book
            isLoading = false
        }
    }

    nonisolated private static func collectGroups(
        rssFolders: [String],
        savedRSS: [String],
        bookGroupStrings: [String],
        savedBook: [String]
    ) async -> (rss: [String], book: [String]) {
        func mergeUnique(_ raw: [String]) -> [String] {
            var seen = Set<String>()
            var result: [String] = []
            for name in raw {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty,
                      let key = PrivacySettingsStore.canonicalGroupKey(trimmed),
                      seen.insert(key).inserted else { continue }
                result.append(trimmed)
            }
            return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        let parsedBookGroups = bookGroupStrings.flatMap {
            $0.split(whereSeparator: { $0 == "," || $0 == ";" || $0 == "，" }).map(String.init)
        }
        return (mergeUnique(rssFolders + savedRSS), mergeUnique(parsedBookGroups + savedBook))
    }
}

// MARK: - 已隱藏作品

private struct HiddenWorksManageView: View {
    private let privacy = PrivacySettingsStore.shared

    var body: some View {
        let _ = privacy.revision
        let works = privacy.settings.hiddenWorks
        PrivateContentLockGate(isLocked: privacy.needsUnlockForPrivateContent) {
            Group {
                if works.isEmpty {
                    ContentUnavailableView(localized("目前沒有已隱藏的作品"), systemImage: "eye.slash")
                } else {
                    List {
                        ForEach(works) { work in
                            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                                Text(work.title)
                                    .font(DSFont.body)
                                    .foregroundStyle(DSColor.textPrimary)
                                if !work.author.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    Text(work.author)
                                        .font(DSFont.caption)
                                        .foregroundStyle(DSColor.textSecondary)
                                }
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button(localized("取消隱藏")) {
                                    privacy.unhideWork(key: work.key)
                                }
                                .tint(DSColor.accent)
                            }
                            .contextMenu {
                                Button {
                                    privacy.unhideWork(key: work.key)
                                } label: {
                                    Label(localized("取消隱藏"), systemImage: "eye")
                                }
                            }
                        }
                    }
                    .softScrollEdges()
                }
            }
        }
        .themedAppSurface(for: .settings)
        .navigationTitle(localized("已隱藏作品"))
        .toolbarTitleDisplayMode(.inline)
    }
}

// MARK: - 已隱藏搜尋詞

private struct HiddenSearchQueriesManageView: View {
    private let privacy = PrivacySettingsStore.shared

    var body: some View {
        let _ = privacy.revision
        let queries = privacy.settings.hiddenSearchQueries
        PrivateContentLockGate(isLocked: privacy.needsUnlockForPrivateContent) {
            Group {
                if queries.isEmpty {
                    ContentUnavailableView(localized("目前沒有已隱藏的搜尋詞"), systemImage: "magnifyingglass.circle")
                } else {
                    List {
                        ForEach(queries, id: \.self) { term in
                            Text(term)
                                .font(DSFont.body)
                                .foregroundStyle(DSColor.textPrimary)
                                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                    Button(localized("取消隱藏")) {
                                        privacy.unhideSearchQuery(term)
                                    }
                                    .tint(DSColor.accent)
                                }
                                .contextMenu {
                                    Button {
                                        privacy.unhideSearchQuery(term)
                                    } label: {
                                        Label(localized("取消隱藏"), systemImage: "eye")
                                    }
                                }
                        }
                    }
                    .softScrollEdges()
                }
            }
        }
        .themedAppSurface(for: .settings)
        .navigationTitle(localized("已隱藏搜尋詞"))
        .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("隱私與歷史紀錄") {
    NavigationStack {
        PrivacySettingsView()
    }
}
