import SwiftUI
import UniformTypeIdentifiers
import UIKit

private enum RSSAddPresentationRoute: Hashable {
    case addSource
    case addFolder
    case importOPML
    case importJSON
    case refresh
}

enum RSSHomeActionRoute: Hashable, CaseIterable {
    case markAllRead
    case toggleHideRead
    case togglePrivacyMode
    case organize
    case manage
    case toggleGrid
    case exportOPML
    case exportJSON
    case settings
}

private enum RSSOPMLDeferredImport {
    case file(Result<[URL], Error>)
    case data(Data)
}

/// 訂閱Tab的根，复用唯一的RSSStore。
struct RSSTabRoot: View {
    var body: some View {
        NavigationStack {
            RSSListView(isTabRoot: true)
        }
    }
}

struct RSSListView: View {
    /// 訂閱Tab根頁用大標題；其他推入入口保持inline。
    var isTabRoot = false
    @StateObject private var store: RSSStore
    @Environment(\.dynamicTypeSize) private var typeSize
    @AppStorage(RSSSourceBrowse.layoutKey) private var showsSourceGrid = false
    @State private var selectedGroup = RSSSourceBrowse.allGroups
    @State private var sourceQuery = ""
    @State private var browseSources: [RSSSource] = []
    @State private var appliedBrowseKey: RSSSourceBrowseKey?
    @State private var showManagement = false

    init(isTabRoot: Bool = false, store: RSSStore = .shared) {
        self.isTabRoot = isTabRoot
        _store = StateObject(wrappedValue: store)
    }
    @Bindable private var gs = GlobalSettings.shared

    @AppStorage("rss_main_feed_hide_read_feeds") private var hideReadFeeds = false
    @AppStorage("rss_main_feed_smart_feeds_expanded") private var smartFeedsExpanded = true
    @AppStorage("rss_main_feed_local_expanded") private var localFeedsExpanded = true

    // 新分组默认展开；返回首页不重新写入用户的折叠选择。
    @State private var collapsedFolderIDs: Set<String> = []
    @State private var showAddSheet = false
    @State private var showAddFolderSheet = false
    @State private var showOPMLImportSheet = false
    @State private var showOPMLExporter = false
    @State private var showJSONImporter = false
    @State private var showJSONExporter = false
    @State private var showJSONURLSheet = false
    @State private var pendingJSONFilePicker = false
    @State private var jsonReview: RSSImportReviewRequest?
    @State private var importMessage = ""
    @State private var showImportResult = false
    @State private var didBackfillSourceMetadata = false
    @State private var safariURL: InAppWebURL?
    @State private var sourceToEdit: RSSSource?
    @State private var folderToRename: RSSFolder?
    @State private var sourceForInfo: RSSSource?
    @State private var sourceSettings: RSSSourceSettingsRoute?
    @State private var deleteTarget: RSSDeleteTarget?
    @State private var isRefreshingAll = false
    @State private var refreshProgress = RSSRefreshProgress()
    @State private var showSettings = false
    @State private var showOrganize = false
    @State private var showLegacyAddChooser = false
    @State private var legacyAddSequence =
        DismissalSequencedPresentation<RSSAddPresentationRoute>()
    @State private var showLegacyTopActionChooser = false
    @State private var legacyTopActionSequence =
        DismissalSequencedPresentation<RSSHomeActionRoute>()
    @State private var pendingOPMLImport: RSSOPMLDeferredImport?

    private var folders: [RSSFolder] {
        store.orderedFolders()
    }

    private var visibleFolders: [RSSFolder] {
        folders.filter { folder in
            !hideReadFeeds || store.unreadCount(for: folder) > 0
        }
    }

    private var rootSources: [RSSSource] {
        visibleSources(store.rootSources())
    }

    private var browseKey: RSSSourceBrowseKey? {
        RSSSourceBrowseKey(store: store, grid: showsSourceGrid, group: selectedGroup,
                           hideRead: hideReadFeeds, query: sourceQuery)
    }

    /// RSS訂閱Tab根頁；其他推入入口仍使用inline標題。
    var body: some View {
        let key = browseKey
        Group {
            ZStack {
                PageBackgroundView(scope: .rss)
                    .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if PrivacySettingsStore.shared.isPrivacyModeActive {
                            PrivacyModeBanner {
                                PrivacySettingsStore.shared.isPrivacyModeActive = false
                            }
                            .padding(.horizontal, -20)
                        }
                        if key?.isSearching != true { smartFeedsSection }
                        if let key {
                            sourceBrowseSection(key)
                        } else {
                            localFeedsSection
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 16)
                    .padding(.bottom, 36)
                    .modifier(RSSRootScrollAnchor(enabled: isTabRoot))
                }
                .rootTabSearchScrollEdges()
                .scrollDismissesKeyboard(.immediately)
                .scrollIndicators(.visible)
                .modifier(RSSHomeSwipeActionsContainer())
            }
            .modifier(RSSListTitle(isTabRoot: isTabRoot))
            .pageBackgroundToolbar(for: .rss)
            .searchable(text: $sourceQuery, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: localized("搜尋訂閱源"))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .toolbar {
                // Two separate glass pills. A ToolbarSpacer (iOS 26+) breaks the
                // auto-merge so the add (+) and options (…) menus sit in their own
                // glass instead of fusing into one.
                ToolbarItem(placement: .topBarTrailing) {
                    rssAddToolbarControl
                }

                #if compiler(>=6.2)
                if #available(iOS 26.0, *) {
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                #endif

                ToolbarItem(placement: .topBarTrailing) {
                    rssTopToolbarControl
                }
            }
            .refreshable {
                await refreshAllSources()
            }
            .safeAreaInset(edge: .bottom) {
                if isRefreshingAll {
                    RSSRefreshProgressBar(progress: refreshProgress)
                }
            }
            .sheet(
                isPresented: $showLegacyAddChooser,
                onDismiss: presentLegacyAddActionAfterChooserDismissal
            ) {
                AdaptiveSheetContainer(maxWidth: DSLayout.readableCompactWidth) {
                    DismissalSequencedActionChooser(
                        title: localized("新增或匯入"),
                        actions: [
                            DismissalSequencedAction(
                                route: .addSource,
                                title: localized("新增 RSS 訂閱"),
                                systemImage: "plus"
                            ),
                            DismissalSequencedAction(
                                route: .addFolder,
                                title: localized("新增資料夾"),
                                systemImage: "folder.badge.plus"
                            ),
                            DismissalSequencedAction(
                                route: .importOPML,
                                title: localized("匯入 OPML"),
                                systemImage: "square.and.arrow.down"
                            ),
                            DismissalSequencedAction(
                                route: .importJSON,
                                title: localized("匯入 Legado JSON"),
                                systemImage: "doc.badge.plus"
                            ),
                            DismissalSequencedAction(
                                route: .refresh,
                                title: localized("刷新全部訂閱"),
                                systemImage: "arrow.clockwise",
                                isEnabled: !isRefreshingAll && !store.sources.isEmpty
                            ),
                        ],
                        onSelect: { legacyAddSequence.select($0) }
                    )
                }
            }
            .sheet(
                isPresented: $showLegacyTopActionChooser,
                onDismiss: presentLegacyTopActionAfterChooserDismissal
            ) {
                AdaptiveSheetContainer(maxWidth: DSLayout.readableCompactWidth) {
                    DismissalSequencedActionChooser(
                        title: localized("更多"),
                        actions: [
                            DismissalSequencedAction(
                                route: .markAllRead,
                                title: localized("標記全部已讀"),
                                systemImage: "checkmark.circle",
                                isEnabled: store.totalUnreadCount() > 0
                            ),
                            DismissalSequencedAction(
                                route: .toggleHideRead,
                                title: hideReadFeeds
                                    ? localized("顯示已讀訂閱")
                                    : localized("隱藏已讀訂閱"),
                                systemImage: hideReadFeeds
                                    ? "line.3.horizontal.decrease.circle.fill"
                                    : "line.3.horizontal.decrease.circle"
                            ),
                            DismissalSequencedAction(
                                route: .togglePrivacyMode,
                                title: PrivacySettingsStore.shared.isPrivacyModeActive
                                    ? localized("退出隱私模式")
                                    : localized("隱私模式"),
                                systemImage: PrivacySettingsStore.shared.isPrivacyModeActive
                                    ? "eye.slash.circle.fill"
                                    : "eye.slash.circle"
                            ),
                            DismissalSequencedAction(
                                route: .manage,
                                title: localized("管理訂閱源"),
                                systemImage: "checklist"
                            ),
                            DismissalSequencedAction(
                                route: .toggleGrid,
                                title: showsSourceGrid ? localized("樹狀列表") : localized("方格顯示"),
                                systemImage: showsSourceGrid ? "list.bullet.indent" : "square.grid.3x3"
                            ),
                            DismissalSequencedAction(
                                route: .organize,
                                title: localized("整理訂閱"),
                                systemImage: "arrow.up.arrow.down",
                                isEnabled: !store.sources.isEmpty
                            ),
                            DismissalSequencedAction(
                                route: .exportOPML,
                                title: localized("匯出 OPML"),
                                systemImage: "square.and.arrow.up",
                                isEnabled: !store.sources.isEmpty
                            ),
                            DismissalSequencedAction(
                                route: .exportJSON,
                                title: localized("匯出 Legado JSON"),
                                systemImage: "doc.badge.arrow.up",
                                isEnabled: !store.sources.isEmpty
                            ),
                            DismissalSequencedAction(
                                route: .settings,
                                title: localized("設定"),
                                systemImage: "gearshape"
                            ),
                        ],
                        onSelect: { legacyTopActionSequence.select($0) }
                    )
                }
            }
            .sheet(isPresented: $showAddSheet) {
                AddRSSSourceSheet(
                    isPresented: $showAddSheet,
                    store: store,
                    gs: gs,
                    folders: folders
                )
            }
            .sheet(isPresented: $showAddFolderSheet) {
                AddRSSFolderSheet(isPresented: $showAddFolderSheet, store: store)
            }
            .sheet(isPresented: $showJSONURLSheet, onDismiss: {
                if pendingJSONFilePicker {
                    pendingJSONFilePicker = false
                    showJSONImporter = true
                }
            }) {
                ImportLegadoJSONURLSheet(isPresented: $showJSONURLSheet, store: store, onFile: {
                    pendingJSONFilePicker = true
                    showJSONURLSheet = false
                })
            }
            .sheet(item: $jsonReview) { request in
                RSSImportReviewSheet(input: request.input, store: store)
            }
            .sheet(
                isPresented: $showOPMLImportSheet,
                onDismiss: presentPendingOPMLImportAfterSheetDismissal
            ) {
                RSSOPMLImportSheet(
                    isPresented: $showOPMLImportSheet,
                    onFileCompletion: { result in
                        pendingOPMLImport = .file(result)
                        showOPMLImportSheet = false
                    },
                    onDataImport: { data in
                        pendingOPMLImport = .data(data)
                        showOPMLImportSheet = false
                    }
                )
            }
            .sheet(item: $safariURL) { url in
                SafariView(url: url)
                    .ignoresSafeArea()
            }
            .sheet(item: $sourceToEdit) { source in
                EditRSSSourceSheet(source: source, store: store)
            }
            .navigationDestination(isPresented: $showManagement) {
                RSSSourceManagementView(store: store)
            }
            .sheet(isPresented: $showOrganize) {
                RSSOrganizeSheet(store: store)
            }
            .sheet(item: $folderToRename) { folder in
                RenameRSSFolderSheet(folder: folder, store: store)
            }
            .navigationDestination(item: $sourceSettings) { route in
                RSSSourceSettingsView(sourceID: route.id, store: store)
            }
            .sheet(item: $sourceForInfo) { source in
                RSSSourceInfoSheet(source: source, store: store)
            }
            .fileExporter(
                isPresented: $showOPMLExporter,
                // 导出文档在初始化时就会编码全部源，不能在每次输入搜索词时构建。
                document: showOPMLExporter ? RSSOPMLDocument(sources: store.sources.sorted(by: { $0.sortOrder < $1.sortOrder })) : nil,
                contentType: RSSOPMLDocument.exportContentType,
                defaultFilename: "yuedu-rss.opml"
            ) { reportExportResult($0, format: .opml) }
            .documentCopyImporter(
                isPresented: $showJSONImporter,
                allowedContentTypes: [.json, .data],
                onCompletion: importLegadoJSON
            )
            .fileExporter(
                isPresented: $showJSONExporter,
                document: showJSONExporter ? RSSJSONDocument(sources: store.sources.sorted(by: { $0.sortOrder < $1.sortOrder })) : nil,
                contentType: .json,
                defaultFilename: "yuedu-rss-legado.json"
            ) { reportExportResult($0, format: .legadoJSON) }
            .sheet(isPresented: $showSettings) {
                RSSSettingsContentView(isPresented: $showSettings)
            }
            .alert(localized("RSS 訂閱"), isPresented: $showImportResult) {
                Button(localized("確定"), role: .cancel) {}
            } message: {
                Text(importMessage)
            }
            .alert(
                deleteTarget?.title ?? localized("刪除"),
                isPresented: Binding(
                    get: { deleteTarget != nil },
                    set: { if !$0 { deleteTarget = nil } }
                ),
                presenting: deleteTarget
            ) { target in
                Button(localized("刪除"), role: .destructive) {
                    performDelete(target)
                }
                Button(localized("取消"), role: .cancel) {}
            } message: { target in
                Text(target.message)
            }
            .task(id: key) {
                guard let key, key != appliedBrowseKey else { return }
                let sources = store.sources, groups = store.folders
                let privacy = PrivacySettingsStore.shared.rssPrivacySnapshot
                let unread = key.hideRead ? Set(sources.filter { !privacy.isPrivate($0) && store.unreadCount(for: $0.id) > 0 }.map(\.id)) : nil
                let result = await Task.detached(priority: .userInitiated) {
                    RSSSourceBrowse.sources(sources, folders: groups, group: key.group, query: key.query, unreadIDs: unread)
                }.value
                guard !Task.isCancelled, key == browseKey else { return }
                browseSources = result
                appliedBrowseKey = key
            }
            .task { await backfillMissingSourceMetadata() }
            .onChange(of: store.folders) { _, _ in
                if selectedGroup != RSSSourceBrowse.allGroups && selectedGroup != RSSSourceBrowse.ungrouped,
                   !store.folders.contains(where: { RSSSourceBrowse.folder($0.id) == selectedGroup }) {
                    selectedGroup = RSSSourceBrowse.allGroups
                }
            }
        }
    }

    private func sourceBrowseSection(_ key: RSSSourceBrowseKey) -> some View {
        VStack(alignment: .leading, spacing: DSSpacing.md) {
            if !key.isSearching {
                RSSSourceGroupPicker(folders: folders, selection: $selectedGroup)
            }
            if !key.canDisplay(appliedBrowseKey) {
                ProgressView().accessibilityLabel(localized("載入中…"))
                    .frame(maxWidth: .infinity)
            } else if browseSources.isEmpty {
                if key.isSearching {
                    UnavailableSearchView(text: key.query)
                } else {
                    ContentUnavailableView(localized(hideReadFeeds && !store.sources.isEmpty ? "沒有未讀訂閱" : "沒有訂閱源"),
                                           systemImage: "newspaper")
                }
            } else if showsSourceGrid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize
                    ? DSLayout.rssSourceGridAccessibleWidth : DSLayout.rssSourceGridMinimumWidth), alignment: .top)],
                          alignment: .leading, spacing: DSSpacing.lg) {
                    ForEach(browseSources) { source in
                        sourceRow(source, indent: 0, grid: true)
                    }
                }
                .accessibilityIdentifier("rss.sourceGrid")
            } else {
                RSSHomeCard {
                    LazyVStack(spacing: 0) {
                        ForEach(browseSources) { source in
                            sourceRow(source, indent: 0)
                                .overlay(alignment: .bottom) { RSSHomeDivider() }
                        }
                    }
                }
            }
        }
    }

    private var smartFeedsSection: some View {
        let _ = PrivacySettingsStore.shared.revision
        return RSSHomeSection(
            title: localized("訂閱"),
            unreadCount: 0,
            isExpanded: $smartFeedsExpanded
        ) {
            ForEach(RSSSmartFeedKind.allCases) { smartFeed in
                NavigationLink(destination: RSSSmartFeedView(kind: smartFeed, store: store)) {
                    RSSMainFeedRow(
                        title: smartFeed.title,
                        unreadCount: store.unreadCount(for: smartFeed),
                        icon: .system(smartFeed.systemImage, tint: smartFeed.tintColor)
                    )
                }
                .buttonStyle(.plain)
                .contextMenu {
                    if store.unreadCount(for: smartFeed) > 0 {
                        Button {
                            store.markAllRead(smartFeed: smartFeed)
                        } label: {
                            Label(localized("標記全部已讀"), systemImage: "checkmark.circle")
                        }
                    }
                }
                .overlay(alignment: .bottom) {
                    RSSHomeDivider()
                }
            }
        }
    }

    private var localFeedsSection: some View {
        let _ = PrivacySettingsStore.shared.revision
        return RSSHomeSection(
            title: localized("本機"),
            unreadCount: store.totalUnreadCount(),
            isExpanded: $localFeedsExpanded
        ) {
            if hideReadFeeds && visibleFolders.isEmpty && rootSources.isEmpty && !store.sources.isEmpty {
                Text(localized("沒有未讀訂閱"))
                    .font(DSFont.body)
                    .foregroundStyle(DSColor.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 26)
                    .padding(.vertical, 14)
            }

            ForEach(visibleFolders) { folder in
                folderRow(folder)
                    .overlay(alignment: .bottom) {
                        RSSHomeDivider()
                    }

                if !collapsedFolderIDs.contains(folder.id) {
                    ForEach(visibleSources(store.sources(in: folder))) { source in
                        sourceRow(source, indent: 36)
                            .overlay(alignment: .bottom) {
                                RSSHomeDivider()
                            }
                    }
                }
            }

            ForEach(rootSources) { source in
                sourceRow(source, indent: 0)
                    .overlay(alignment: .bottom) {
                        RSSHomeDivider()
                    }
            }
        }
    }

    private func folderRow(_ folder: RSSFolder) -> some View {
        let _ = PrivacySettingsStore.shared.revision
        let isExpanded = !collapsedFolderIDs.contains(folder.id)
        let isPrivateGroup = PrivacySettingsStore.shared.isRSSGroupPrivate(folder.name)
        let unreadCount = isPrivateGroup ? 0 : store.unreadCount(for: folder)

        return Button {
            toggleFolder(folder)
        } label: {
            RSSMainFeedFolderRow(
                title: folder.name,
                unreadCount: unreadCount,
                isExpanded: isExpanded,
                isPrivate: isPrivateGroup
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            if unreadCount > 0 {
                Button {
                    store.markAllRead(in: folder)
                } label: {
                    Label(localized("標記全部已讀"), systemImage: "checkmark.circle")
                }
            }

            Button {
                let nextPrivate = !isPrivateGroup
                Task {
                    await PrivacySettingsStore.shared.applyRSSGroupPrivate(nextPrivate, groupName: folder.name, store: store)
                }
            } label: {
                Label(
                    isPrivateGroup ? localized("取消私密分組") : localized("設為私密分組"),
                    systemImage: isPrivateGroup ? "lock.open" : "lock.fill"
                )
            }

            Button {
                folderToRename = folder
            } label: {
                Label(localized("重新命名"), systemImage: "pencil")
            }

            Button(role: .destructive) {
                deleteTarget = .folder(folder)
            } label: {
                Label(localized("刪除"), systemImage: "trash")
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            folderSwipeActions(folder)
        }
        .accessibilityActions {
            if !RSSHomeRowSwipe.opens {
                folderSwipeActions(folder)
            }
        }
    }

    @ViewBuilder
    private func folderSwipeActions(_ folder: RSSFolder) -> some View {
        RSSHomeRowAction(title: localized("刪除"), systemImage: "trash", role: .destructive) {
            deleteTarget = .folder(folder)
        }

        RSSHomeRowAction(title: localized("重新命名"), systemImage: "pencil") {
            folderToRename = folder
        }
        .tint(.orange)
    }

    private func sourceRow(_ source: RSSSource, indent: CGFloat, grid: Bool = false) -> some View {
        let privacy = PrivacySettingsStore.shared
        let _ = privacy.revision
        let isPrivate = privacy.isRSSSourcePrivate(source)
        let isLocked = privacy.isRSSSourceLocked(source)
        let isDirectlyPrivate = privacy.isRSSSourceDirectlyPrivate(source.id)
        return NavigationLink(destination: RSSFeedView(source: source, store: store)) {
            if grid {
                RSSSourceGridLabel(source: source, unreadCount: isPrivate ? 0 : store.unreadCount(for: source.id), isPrivate: isPrivate, isLocked: isLocked)
            } else {
                RSSMainFeedRow(
                    title: source.name,
                    unreadCount: isPrivate ? 0 : store.unreadCount(for: source.id),
                    icon: .source(source),
                    indent: indent,
                    isPrivate: isPrivate,
                    isLocked: isLocked
                )
            }
        }
        .accessibilityIdentifier("rss.source.\(source.id)")
        .buttonStyle(.plain)
        .tint(.primary)
        .contextMenu {
            Button {
                authorizeSourceAction(source) { sourceForInfo = source }
            } label: {
                Label(localized("取得資訊"), systemImage: "info.circle")
            }

            Button {
                let nextPrivate = !isDirectlyPrivate
                Task {
                    await privacy.applyRSSSourcesPrivate(nextPrivate, sourceIDs: [source.id], store: store)
                }
            } label: {
                Label(
                    isDirectlyPrivate ? localized("取消私密") : localized("設為私密"),
                    systemImage: isDirectlyPrivate ? "lock.open" : "lock.fill"
                )
            }

            if let homeRoute = source.homepageLinkRoute, homeRoute != .unopenable {
                Button {
                    authorizeSourceAction(source) { open(homeRoute) }
                } label: {
                    Label(localized("開啟首頁"), systemImage: "safari")
                }
            }

            Button {
                authorizeSourceAction(source) { copyURLString(source.url) }
            } label: {
                Label(localized("複製訂閱 URL"), systemImage: "doc.on.doc")
            }

            if let homepageURL = source.homepageURL, URL(string: homepageURL) != nil {
                Button {
                    authorizeSourceAction(source) { copyURLString(homepageURL) }
                } label: {
                    Label(localized("複製首頁 URL"), systemImage: "doc.on.doc")
                }
            }

            if !isPrivate, store.unreadCount(for: source.id) > 0 {
                Button {
                    store.markAllRead(sourceID: source.id)
                } label: {
                    Label(localized("標記全部已讀"), systemImage: "checkmark.circle")
                }
            }

            Button {
                authorizeSourceAction(source) { sourceToEdit = source }
            } label: {
                Label(localized("編輯訂閱"), systemImage: "pencil")
            }

            if source.usesLegadoRuntime {
                Button {
                    sourceSettings = RSSSourceSettingsRoute(id: source.id)
                } label: {
                    Label(localized("來源設定"), systemImage: "slider.horizontal.3")
                }
            }

            Button(role: .destructive) {
                deleteTarget = .source(source)
            } label: {
                Label(localized("刪除"), systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            sourceLeadingSwipeActions(source)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            sourceTrailingSwipeActions(source)
        }
        .accessibilityActions {
            if !RSSHomeRowSwipe.opens {
                sourceLeadingSwipeActions(source)
                sourceTrailingSwipeActions(source)
            }
        }
    }

    @ViewBuilder
    private func sourceLeadingSwipeActions(_ source: RSSSource) -> some View {
        if !PrivacySettingsStore.shared.isRSSSourcePrivate(source), store.unreadCount(for: source.id) > 0 {
            RSSHomeRowAction(title: localized("標記全部已讀"), systemImage: "checkmark.circle") {
                store.markAllRead(sourceID: source.id)
            }
            .tint(DSColor.swipeAction)
        }
    }

    @ViewBuilder
    private func sourceTrailingSwipeActions(_ source: RSSSource) -> some View {
        RSSHomeRowAction(title: localized("刪除"), systemImage: "trash", role: .destructive) {
            deleteTarget = .source(source)
        }

        RSSHomeRowAction(title: localized("編輯訂閱"), systemImage: "pencil") {
            authorizeSourceAction(source) { sourceToEdit = source }
        }
        .tint(.orange)
    }

    private func authorizeSourceAction(_ source: RSSSource, action: @escaping @MainActor () -> Void) {
        let privacy = PrivacySettingsStore.shared
        guard privacy.isRSSSourceLocked(source) else {
            action()
            return
        }
        Task {
            let outcome = await privacy.authorizeUnprotectIfNeeded(reason: localized("驗證身份以存取私密內容"))
            if outcome == .authenticated {
                action()
            }
        }
    }

    private func visibleSources(_ sources: [RSSSource]) -> [RSSSource] {
        let privacy = PrivacySettingsStore.shared
        return sources.filter { source in
            !hideReadFeeds || (!privacy.isRSSSourcePrivate(source) && store.unreadCount(for: source.id) > 0)
        }
    }

    private func toggleFolder(_ folder: RSSFolder) {
        if collapsedFolderIDs.remove(folder.id) == nil {
            collapsedFolderIDs.insert(folder.id)
        }
    }

    private func performDelete(_ target: RSSDeleteTarget) {
        switch target {
        case .source(let source):
            store.removeSources(ids: [source.id])
        case .folder(let folder):
            collapsedFolderIDs.remove(folder.id)
            store.removeFolder(folder, deleteSources: true)
        }
        deleteTarget = nil
    }

    private func source(for id: String) -> RSSSource? {
        store.source(id: id)
    }

    @MainActor
    private func backfillMissingSourceMetadata() async {
        guard !didBackfillSourceMetadata else { return }
        didBackfillSourceMetadata = true

        let privacy = PrivacySettingsStore.shared
        let candidates = store.sources.filter { source in
            source.enabled && !source.hasLegadoSignature && !privacy.isRSSSourceLocked(source) && (
                source.homepageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false ||
                source.faviconURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false
            )
        }

        await RSSFeedRefreshService.refreshAll(store: store, sourceIDs: Set(candidates.map(\.id)))
    }

    @MainActor
    private func refreshAllSources() async {
        guard !isRefreshingAll else { return }
        let privacy = PrivacySettingsStore.shared
        let sources = store.sources.filter { $0.enabled && !$0.opensAsWebPage && !privacy.isRSSSourceLocked($0) }
        guard !sources.isEmpty else { return }

        isRefreshingAll = true
        refreshProgress = RSSRefreshProgress(completed: 0, total: sources.count)
        defer {
            isRefreshingAll = false
        }

        await RSSFeedRefreshService.refreshAll(store: store, onProgress: { completed, total in
            refreshProgress = RSSRefreshProgress(completed: completed, total: total)
        })
    }

    private func importLegadoJSON(_ result: Result<ImportedDocumentCopy, Error>) {
        switch result {
        case .success(let file):
            jsonReview = .init(input: .file(file.url), copiedFile: file)
        case .failure(let error):
            guard (error as NSError).code != NSUserCancelledError else { return }
            importMessage = DiagnosticRedactor.redact(error.localizedDescription)
            showImportResult = true
        }
    }

    private func reportExportResult(_ result: Result<URL, Error>, format: RSSExportReport.Format) {
        guard let message = RSSExportReport.failureMessage(for: result, format: format) else { return }
        importMessage = message
        showImportResult = true
    }

    private func importOPML(_ pending: RSSOPMLDeferredImport) async {
        do {
            let input: RSSOPMLParser.Input
            switch pending {
            case .file(let result):
                guard let url = try result.get().first else { return }
                input = .file(url)
            case .data(let data):
                input = .data(data)
            }
            let ids = try await store.importOPML(input)
            importMessage = String(format: localized("已匯入 %d 個訂閱源"), ids.count)
            showImportResult = true
            if !ids.isEmpty { await RSSFeedRefreshService.refreshAll(store: store, sourceIDs: ids) }
        } catch is CancellationError {
            return
        } catch {
            let reason = (error as? RSSImportService.Issue)?.message ?? error.localizedDescription
            importMessage = String(format: localized("OPML 匯入失敗：%@"), reason)
            showImportResult = true
        }
    }

    /// A link another app owns opens through `UIApplication`, not the environment's
    /// `openURL`: on iOS 17 this page must not read `openURL` at all. While it did, opening
    /// a feed kept the main thread busy for good, on the feed and after coming back from it
    /// (iOS 17.5 simulator, 2026-10-26): inside one Core Animation commit's SwiftUI layout,
    /// the page redrew with 「`_openURL` changed」 as its only changed input — about 85
    /// times a second under UI testing, and launched with none attached it looped the
    /// same way. Without the read it settles at once. iOS 27.0 never hung there. Not measured, inferred: iOS 17 hands
    /// a pushed page a new `OpenURLAction` that never equals the last whenever it rebuilds
    /// the page's environment, and this page's redraw makes it rebuild again. The system's
    /// own action does the same as this for a URL it does not route in-app.
    private func open(_ route: RSSLinkRoute) {
        switch route {
        case .inApp(let webURL):
            safariURL = webURL
        case .system(let url):
            UIApplication.shared.open(url) { accepted in
                if !accepted { RSSLinkRoute.logUnhandled(url) }
            }
        case .unopenable:
            break
        }
    }

    private func copyURLString(_ urlString: String) {
        UIPasteboard.general.string = urlString
    }

    @ViewBuilder
    private var rssAddToolbarControl: some View {
        if MenuModalPresentationPolicy.requiresDismissalSequencedChooser {
            Button {
                legacyAddSequence.cancel()
                showLegacyAddChooser = true
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel(localized("新增或匯入"))
        } else {
            RSSHomeAddMenu(
                isRefreshingAll: isRefreshingAll,
                hasSources: !store.sources.isEmpty,
                onAddSource: { showAddSheet = true },
                onAddFolder: { showAddFolderSheet = true },
                onRefresh: { Task { await refreshAllSources() } },
                onImportOPML: { showOPMLImportSheet = true },
                onImportJSON: { showJSONURLSheet = true }
            )
        }
    }

    @ViewBuilder
    private var rssTopToolbarControl: some View {
        if MenuModalPresentationPolicy.requiresDismissalSequencedChooser {
            Button {
                legacyTopActionSequence.cancel()
                showLegacyTopActionChooser = true
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(localized("更多"))
        } else {
            RSSHomeTopMenu(
                hideReadFeeds: hideReadFeeds,
                isPrivacyModeActive: PrivacySettingsStore.shared.isPrivacyModeActive,
                hasSources: !store.sources.isEmpty,
                hasUnreadArticles: store.totalUnreadCount() > 0,
                onToggleHideRead: { hideReadFeeds.toggle() },
                onTogglePrivacyMode: { PrivacySettingsStore.shared.isPrivacyModeActive.toggle() },
                onMarkAllRead: { store.markAllRead() },
                onOrganize: { showOrganize = true },
                showsGrid: showsSourceGrid,
                onToggleGrid: { showsSourceGrid.toggle() },
                onManage: { showManagement = true },
                onExportOPML: { showOPMLExporter = true },
                onExportJSON: { showJSONExporter = true },
                onSettings: { showSettings = true }
            )
        }
    }

    private func presentLegacyAddActionAfterChooserDismissal() {
        guard let route = legacyAddSequence.consumeAfterDismissal() else {
            return
        }
        switch route {
        case .addSource:
            showAddSheet = true
        case .addFolder:
            showAddFolderSheet = true
        case .importOPML:
            showOPMLImportSheet = true
        case .importJSON:
            showJSONURLSheet = true
        case .refresh:
            Task { await refreshAllSources() }
        }
    }

    private func presentLegacyTopActionAfterChooserDismissal() {
        guard let route = legacyTopActionSequence.consumeAfterDismissal() else {
            return
        }
        switch route {
        case .markAllRead:
            store.markAllRead()
        case .toggleHideRead:
            hideReadFeeds.toggle()
        case .togglePrivacyMode:
            PrivacySettingsStore.shared.isPrivacyModeActive.toggle()
        case .organize:
            showOrganize = true
        case .manage:
            showManagement = true
        case .toggleGrid:
            showsSourceGrid.toggle()
        case .exportOPML:
            showOPMLExporter = true
        case .exportJSON:
            showJSONExporter = true
        case .settings:
            showSettings = true
        }
    }

    private func presentPendingOPMLImportAfterSheetDismissal() {
        guard let pendingOPMLImport else { return }
        self.pendingOPMLImport = nil
        Task { await importOPML(pendingOPMLImport) }
    }
}

private struct RSSRefreshProgress: Equatable {
    var completed: Int = 0
    var total: Int = 0
}

private enum RSSDeleteTarget: Identifiable {
    case source(RSSSource)
    case folder(RSSFolder)

    var id: String {
        switch self {
        case .source(let source):
            return "source-\(source.id)"
        case .folder(let folder):
            return "folder-\(folder.id)"
        }
    }

    var title: String {
        switch self {
        case .source:
            return localized("刪除訂閱源")
        case .folder:
            return localized("刪除資料夾")
        }
    }

    var message: String {
        switch self {
        case .source(let source):
            return String(format: localized("確定要刪除「%@」訂閱源嗎？"), source.name)
        case .folder(let folder):
            return String(format: localized("確定要刪除「%@」資料夾以及其中的訂閱源嗎？"), folder.name)
        }
    }

}

private struct RSSHomeCard<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            // Keeps its own systemBackground fill rather than DSColor.surface — that is
            // the card color this screen shipped with, and 分組卡片 off has to reproduce it.
            .interfaceCardSurface(fill: Color(.systemBackground))
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

private struct RSSHomeSection<Content: View>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let unreadCount: Int
    @Binding var isExpanded: Bool
    let content: Content

    init(
        title: String,
        unreadCount: Int,
        isExpanded: Binding<Bool>,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.unreadCount = unreadCount
        self._isExpanded = isExpanded
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                withAnimation(reduceMotion ? nil : DSAnimation.fast) {
                    isExpanded.toggle()
                }
            } label: {
                HStack {
                    Text(title)
                        .font(DSFont.title3.weight(.bold))
                        .foregroundStyle(DSColor.textPrimary)

                    Spacer()

                    if !isExpanded && unreadCount > 0 {
                        Text(unreadCount.formatted())
                            .font(DSFont.subheadline.weight(.semibold))
                            .foregroundStyle(DSColor.textSecondary)
                    }

                    Image(systemName: "chevron.down")
                        .font(DSFont.fixed(size: 17, weight: .bold))
                        .foregroundStyle(DSColor.textPrimary)
                        .rotationEffect(.degrees(isExpanded ? 0 : -90))
                }
                .padding(.horizontal, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                RSSHomeCard {
                    VStack(spacing: 0) {
                        content
                    }
                }
            }
        }
    }
}

/// The page is a ScrollView, not a List, and a row's `swipeActions` open outside a List only
/// in a container marked `swipeActionsContainer()` (iOS 27). The `#if compiler` guard keeps
/// the iOS 27 API out of older toolchains: Swift 6.4 is the iOS 27 SDK's. `RSSHomeRowSwipe`
/// says the same of a row and must agree with it.
private struct RSSHomeSwipeActionsContainer: ViewModifier {
    func body(content: Content) -> some View {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) {
            content.swipeActionsContainer()
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private enum RSSHomeRowSwipe {
    /// Whether a row's swipe actions open (`RSSHomeSwipeActionsContainer`). Only then does
    /// VoiceOver offer them as the row's actions — on iOS 17.5 the rows had no custom actions
    /// at all, context menu and all — so where they do not open the rows add them as
    /// accessibility actions, and where they do, not again. Once the app requires iOS 27 the
    /// accessibility actions can go.
    static var opens: Bool {
        #if compiler(>=6.4)
        if #available(iOS 27.0, *) { return true }
        #endif
        return false
    }
}

/// A row's swipe action. Revealed in iOS 27's swipe container, a `Label` is read with its
/// symbol named after it too — 「編輯訂閱、編輯訂閱」 (iOS 27.0 simulator) — so the button
/// names itself once. A List's swipe buttons read once without it. It can go once the
/// container reads a `Label` once: `RSSHomeSwipeActionsUITests` finds each revealed button
/// by its exact label, so it passes without the override then.
private struct RSSHomeRowAction: View {
    let title: String
    let systemImage: String
    var role: ButtonRole?
    let action: () -> Void

    var body: some View {
        Button(role: role, action: action) {
            Label(title, systemImage: systemImage)
        }
        .accessibilityLabel(title)
    }
}

private struct RSSHomeDivider: View {
    var body: some View {
        Divider()
            .padding(.leading, 58)
    }
}

private struct RSSHomeAddMenu: View {
    let isRefreshingAll: Bool
    let hasSources: Bool
    let onAddSource: () -> Void
    let onAddFolder: () -> Void
    let onRefresh: () -> Void
    let onImportOPML: () -> Void
    let onImportJSON: () -> Void

    var body: some View {
        Menu {
            Button {
                onAddSource()
            } label: {
                Label(localized("新增 RSS 訂閱"), systemImage: "plus")
            }

            Button {
                onAddFolder()
            } label: {
                Label(localized("新增資料夾"), systemImage: "folder.badge.plus")
            }

            Divider()

            Button {
                onImportOPML()
            } label: {
                Label(localized("匯入 OPML"), systemImage: "square.and.arrow.down")
            }

            Button {
                onImportJSON()
            } label: {
                Label(localized("匯入 Legado JSON"), systemImage: "doc.badge.plus")
            }

            Divider()

            Button {
                onRefresh()
            } label: {
                Label(localized("刷新全部訂閱"), systemImage: "arrow.clockwise")
            }
            .disabled(isRefreshingAll || !hasSources)
        } label: {
            Image(systemName: "plus")
        }
        .accessibilityLabel(localized("新增或匯入"))
    }
}

private struct RSSHomeTopMenu: View {
    let hideReadFeeds: Bool
    let isPrivacyModeActive: Bool
    let hasSources: Bool
    let hasUnreadArticles: Bool
    let onToggleHideRead: () -> Void
    let onTogglePrivacyMode: () -> Void
    let onMarkAllRead: () -> Void
    let onOrganize: () -> Void
    let showsGrid: Bool
    let onToggleGrid: () -> Void
    let onManage: () -> Void
    let onExportOPML: () -> Void
    let onExportJSON: () -> Void
    let onSettings: () -> Void

    var body: some View {
        Menu {
            Button(action: onTogglePrivacyMode) {
                Label(
                    localized(isPrivacyModeActive ? "退出隱私模式" : "隱私模式"),
                    systemImage: isPrivacyModeActive ? "eye.slash.circle.fill" : "eye.slash.circle"
                )
            }
            Divider()
            Button(action: onManage) {
                Label(localized("管理訂閱源"), systemImage: "checklist")
            }
            Button(action: onToggleGrid) {
                Label(localized(showsGrid ? "樹狀列表" : "方格顯示"), systemImage: showsGrid ? "list.bullet.indent" : "square.grid.3x3")
            }
            Divider()
            Button {
                onMarkAllRead()
            } label: {
                Label(localized("標記全部已讀"), systemImage: "checkmark.circle")
            }
            .disabled(!hasUnreadArticles)

            Button {
                onToggleHideRead()
            } label: {
                Label(
                    hideReadFeeds ? localized("顯示已讀訂閱") : localized("隱藏已讀訂閱"),
                    systemImage: hideReadFeeds ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                )
            }

            Button {
                onOrganize()
            } label: {
                Label(localized("整理訂閱"), systemImage: "arrow.up.arrow.down")
            }
            .disabled(!hasSources)

            Divider()

            Button {
                onExportOPML()
            } label: {
                Label(localized("匯出 OPML"), systemImage: "square.and.arrow.up")
            }
            .disabled(!hasSources)

            Button {
                onExportJSON()
            } label: {
                Label(localized("匯出 Legado JSON"), systemImage: "doc.badge.arrow.up")
            }
            .disabled(!hasSources)

            Divider()

            Button {
                onSettings()
            } label: {
                Label(localized("設定"), systemImage: "gearshape")
            }
        } label: {
            Image(systemName: "ellipsis")
        }
        .accessibilityLabel(localized("更多"))
    }
}

private struct RSSSettingsContentView: View {
    @Binding var isPresented: Bool

    var body: some View {
        SettingsView()
            .environmentObject(BookStore())

            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        isPresented = false
                    } label: {
                        Label(localized("完成"), systemImage: "checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel(localized("完成"))
                }
            }
    }
}

struct RSSOPMLImportSheet: View {
    @Binding var isPresented: Bool
    let onFileCompletion: (Result<[URL], Error>) -> Void
    let onDataImport: (Data) -> Void

    @State private var showFileImporter = false
    @State private var urlString = ""
    @State private var isLoading = false
    @State private var message = ""
    @State private var showMessage = false

    private var opmlContentTypes: [UTType] {
        var contentTypes: [UTType] = []
        if let opmlByExtension = UTType(filenameExtension: "opml") {
            contentTypes.append(opmlByExtension)
        }
        if let registeredOPML = UTType("org.opml.opml") {
            contentTypes.append(registeredOPML)
        }
        contentTypes.append(.xml)
        return contentTypes
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(localized("OPML 網址")).foregroundStyle(DSColor.textSecondary)) {
                    TextField("https://example.com/subscriptions.opml", text: $urlString)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()

                    Button {
                        Task { await importFromURL() }
                    } label: {
                        Label(localized("從網址匯入 OPML"), systemImage: "link.badge.plus")
                    }
                    .disabled(urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
                }
                .interfaceSectionSurface()

                Section(header: Text(localized("本機文件")).foregroundStyle(DSColor.textSecondary)) {
                    Button {
                        showFileImporter = true
                    } label: {
                        Label(localized("選取 OPML 文件"), systemImage: "doc.badge.plus")
                    }
                }
                .interfaceSectionSurface()

            }
            .softScrollEdges()
                .navigationTitle(localized("匯入 OPML"))
                .toolbarTitleDisplayMode(.inline)
                .themedAppSurface(for: .rss)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            isPresented = false
                        } label: {
                            Label(localized("關閉"), systemImage: "xmark")
                                .labelStyle(.iconOnly)
                        }
                    }
                }
                .alert(localized("匯入 OPML"), isPresented: $showMessage) {
                    Button(localized("確定"), role: .cancel) {}
                } message: {
                    Text(message)
                }
            .disabled(isLoading)
            .overlay {
                if isLoading {
                    ProgressView(localized("匯入中，請稍候…"))
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: opmlContentTypes,
                allowsMultipleSelection: false
            ) { result in
                onFileCompletion(result)
            }
        }
    }

    @MainActor
    private func importFromURL() async {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme) else {
            message = "❌ \(localized("RSS URL 無效"))"
            showMessage = true
            return
        }

        isLoading = true
        defer { isLoading = false }

        do {
            let (data, response) = try await BoundedResponseLoader.load(
                URLRequest(url: url), session: .trusting, limit: RSSImportService.Limits().bytesPerDocument, transport: "rss.opml"
            )
            if let httpResponse = response as? HTTPURLResponse,
               !(200...299).contains(httpResponse.statusCode) {
                throw URLError(.badServerResponse)
            }

            onDataImport(data)
        } catch {
            message = "❌ \(String(format: localized("OPML 匯入失敗：%@"), error.localizedDescription))"
            showMessage = true
        }
    }
}

private extension RSSSmartFeedKind {
    var tintColor: Color {
        switch self {
        case .today:
            return .blue
        case .allUnread:
            return DSColor.accent
        case .starred:
            return .yellow
        }
    }
}

private enum RSSMainFeedIcon {
    case source(RSSSource)
    case system(String, tint: Color)
}

private struct RSSMainFeedSectionHeader: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let title: String
    let unreadCount: Int
    @Binding var isExpanded: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "chevron.down")
                .font(DSFont.fixed(size: 11, weight: .semibold))
                .rotationEffect(.degrees(isExpanded ? 0 : -90))

            Text(title)
                .font(DSFont.footnote.weight(.semibold))

            Spacer()

            if !isExpanded && unreadCount > 0 {
                Text(unreadCount.formatted())
                    .font(DSFont.footnote.weight(.semibold))
                    .foregroundStyle(DSColor.textSecondary)
            }
        }
        .foregroundStyle(DSColor.textSecondary)
        .contentShape(Rectangle())
        .onTapGesture {
            withAnimation(reduceMotion ? nil : DSAnimation.fast) {
                isExpanded.toggle()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

private struct RSSMainFeedFolderRow: View {
    let title: String
    let unreadCount: Int
    let isExpanded: Bool
    var isPrivate: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isPrivate ? "folder.fill.badge.person.crop" : "folder")
                .font(DSFont.fixed(size: 20, weight: .semibold))
                .foregroundStyle(DSColor.accent)
                .frame(width: 32, height: 32)
                .accessibilityHidden(true)

            Text(title)
                .font(DSFont.body)
                .foregroundStyle(DSColor.textPrimary)
                .lineLimit(1)

            if isPrivate {
                Image(systemName: "lock.fill")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.textSecondary)
                    .accessibilityHidden(true)
            }

            Spacer()

            if !isExpanded && unreadCount > 0 {
                Text(unreadCount.formatted())
                    .font(DSFont.body)
                    .foregroundStyle(DSColor.textSecondary)
            }

            Image(systemName: "chevron.down")
                .font(DSFont.fixed(size: 13, weight: .bold))
                .foregroundStyle(DSColor.textSecondary)
                .rotationEffect(.degrees(isExpanded ? 0 : -90))
                .frame(width: 16)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 24)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(isPrivate ? localized("私密") : "")
    }
}

private struct RSSMainFeedRow: View {
    let title: String
    let unreadCount: Int
    let icon: RSSMainFeedIcon
    var indent: CGFloat = 0
    var isPrivate: Bool = false
    var isLocked: Bool = false

    var body: some View {
        HStack(spacing: 10) {
            iconView

            Text(title)
                .font(DSFont.body)
                .foregroundStyle(DSColor.textPrimary)
                .lineLimit(1)

            if isPrivate {
                Image(systemName: "lock.fill")
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.textSecondary)
                    .accessibilityHidden(true)
            }

            Spacer()

            if unreadCount > 0 {
                Text(unreadCount.formatted())
                    .font(DSFont.body)
                    .foregroundStyle(DSColor.textSecondary)
            }
        }
        .padding(.leading, 24 + indent)
        .padding(.trailing, 24)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityValue(isPrivate ? localized("私密") : "")
    }

    @ViewBuilder
    private var iconView: some View {
        switch icon {
        case .source(let source):
            RSSFaviconView(source: source, size: 26, isLocked: isLocked)
                .frame(width: 32, height: 32)
        case .system(let imageName, let tint):
            Image(systemName: imageName)
                .font(DSFont.fixed(size: 24, weight: .regular))
                .foregroundStyle(tint)
                .frame(width: 32, height: 32)
        }
    }
}

private struct RSSRefreshProgressBar: View {
    let progress: RSSRefreshProgress

    var body: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
            Text(String(format: localized("已刷新 %d / %d"), progress.completed, progress.total))
                .font(DSFont.footnote)
                .foregroundStyle(DSColor.textSecondary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }
}

// MARK: - JSON Document

struct RSSJSONDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, .data] }
    static var writableContentTypes: [UTType] { [.json] }

    /// The export, kept as built. A failure stays a failure until the system asks for the file:
    /// `fileWrapper` throws it, `.fileExporter` completes with `.failure`, and the screen reports
    /// it. Turning it into empty `Data` would save a blank file and say nothing.
    private let exported: Result<Data, Error>

    init(
        sources: [RSSSource],
        export: ([RSSSource]) throws -> Data = LegadoSourceJSONParser.export(sources:)
    ) {
        exported = Result { try export(sources) }
    }

    func exportedData() throws -> Data { try exported.get() }

    // Required by `FileDocument`, but never called: this document is only handed to
    // `.fileExporter`. JSON is imported through `fileImporter` and `LegadoSourceJSONParser`.
    init(configuration: ReadConfiguration) throws {
        exported = .success(configuration.file.regularFileContents ?? Data())
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: try exportedData())
    }
}

// MARK: - Add Source Sheet

struct AddRSSSourceSheet: View {
    private static let rootFolderID = "__rss_root_folder__"

    @Binding var isPresented: Bool
    @ObservedObject var store: RSSStore
    @Bindable var gs: GlobalSettings
    let folders: [RSSFolder]

    @State private var name = ""
    @State private var url = ""
    @State private var selectedFolderID = Self.rootFolderID
    @State private var isLoading = false

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(localized("來源名稱（選填）")).foregroundStyle(DSColor.textSecondary)) {
                    TextField(localized("留空將自動從 RSS 抓取"), text: $name)
                }
                .interfaceSectionSurface()
                Section(header: Text(localized("RSS 網址")).foregroundStyle(DSColor.textSecondary)) {
                    TextField("https://", text: $url)
                        .keyboardType(.URL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                }
                .interfaceSectionSurface()
                Section(header: Text(localized("資料夾")).foregroundStyle(DSColor.textSecondary)) {
                    Picker(localized("資料夾"), selection: $selectedFolderID) {
                        Text(localized("無資料夾")).tag(Self.rootFolderID)
                        ForEach(folders) { folder in
                            Text(folder.name).tag(folder.id)
                        }
                    }
                }
                .interfaceSectionSurface()
            }
            .softScrollEdges()
            .navigationTitle(localized("新增 RSS 訂閱"))
            .toolbarTitleDisplayMode(.inline)
            .themedAppSurface(for: .rss)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isPresented = false
                    } label: {
                        Label(localized("取消"), systemImage: "xmark")
                            .labelStyle(.iconOnly)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await addSource() }
                    } label: {
                        Label(localized("動作：新增"), systemImage: "checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLoading)
                }
            }
            .overlay {
                if isLoading {
                    ProgressView(localized("正在抓取 RSS 資訊…"))
                        .padding()
                        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    @MainActor
    private func addSource() async {
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else { return }

        isLoading = true
        defer { isLoading = false }

        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var finalName = trimmedName

        if finalName.isEmpty {
            let tempSource = RSSSource(name: "Temp", url: trimmedURL, sortOrder: 0)
            let fetcher = RSSFetcher()
            await fetcher.fetchItems(from: tempSource, metadata: nil)

            if case let .updated(_, _, feedInfo) = fetcher.response, let feedTitle = feedInfo?.title, !feedTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalName = feedTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let firstItemTitle = fetcher.items.first?.title, !firstItemTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                finalName = firstItemTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let host = URL(string: trimmedURL)?.host {
                finalName = host
            } else {
                finalName = "RSS Source"
            }
        }

        let folder = folders.first { $0.id == selectedFolderID }
        let source = RSSSource(
            name: finalName,
            url: trimmedURL,
            sortOrder: store.nextSourceSortOrder(in: folder),
            sourceGroup: folder?.name
        )
        store.addSource(source)
        await refreshInitialArticles(for: source)
        isPresented = false
    }

    @MainActor
    private func refreshInitialArticles(for source: RSSSource) async {
        let fetcher = RSSFetcher()
        await fetcher.fetchItems(from: source, metadata: nil)
        guard fetcher.error == nil else { return }

        store.applyResolvedFeedURL(fetcher.resolvedFeedURL, homepageURL: fetcher.resolvedHomepageURL, to: source.id)
        if let response = fetcher.response {
            store.applyFeedResponse(response, for: source.id)
        } else {
            store.mergeFetchedItems(fetcher.items, for: source.id)
        }
    }
}

struct AddRSSFolderSheet: View {
    @Binding var isPresented: Bool
    @ObservedObject var store: RSSStore

    @State private var name = ""

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(localized("資料夾名稱")).foregroundStyle(DSColor.textSecondary)) {
                    TextField(localized("資料夾名稱"), text: $name)
                }
                .interfaceSectionSurface()
            }
            .softScrollEdges()
            .navigationTitle(localized("新增資料夾"))
            .toolbarTitleDisplayMode(.inline)
            .themedAppSurface(for: .rss)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isPresented = false
                    } label: {
                        Label(localized("取消"), systemImage: "xmark")
                            .labelStyle(.iconOnly)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        addFolder()
                    } label: {
                        Label(localized("動作：新增"), systemImage: "checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func addFolder() {
        _ = store.addFolder(named: name)
        isPresented = false
    }
}

struct RenameRSSFolderSheet: View {
    let folder: RSSFolder
    @ObservedObject var store: RSSStore
    @Environment(\.dismiss) private var dismiss

    @State private var name: String

    init(folder: RSSFolder, store: RSSStore) {
        self.folder = folder
        self.store = store
        _name = State(initialValue: folder.name)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(localized("資料夾名稱")).foregroundStyle(DSColor.textSecondary)) {
                    TextField(localized("資料夾名稱"), text: $name)
                }
                .interfaceSectionSurface()
            }
            .softScrollEdges()
            .navigationTitle(localized("重新命名"))
            .toolbarTitleDisplayMode(.inline)
            .themedAppSurface(for: .rss)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        dismiss()
                    } label: {
                        Label(localized("取消"), systemImage: "xmark")
                            .labelStyle(.iconOnly)
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        var updated = folder
                        updated.name = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        store.updateFolder(updated)
                        dismiss()
                    } label: {
                        Label(localized("儲存"), systemImage: "checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct RSSSourceInfoSheet: View {
    let source: RSSSource
    @ObservedObject var store: RSSStore
    @Environment(\.dismiss) private var dismiss

    private var currentSource: RSSSource {
        store.source(id: source.id) ?? source
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(header: Text(localized("基本資訊")).foregroundStyle(DSColor.textSecondary)) {
                    ThemedLabeledContent(localized("來源名稱"), value: currentSource.name)
                    ThemedLabeledContent(localized("RSS 網址"), value: currentSource.url)
                    if let homepageURL = currentSource.homepageURL, !homepageURL.isEmpty {
                        ThemedLabeledContent(localized("首頁"), value: homepageURL)
                    }
                    if let faviconURL = currentSource.displayFaviconURL, !faviconURL.isEmpty {
                        ThemedLabeledContent(localized("圖示"), value: faviconURL)
                    }
                    if let group = currentSource.sourceGroup, !group.isEmpty {
                        ThemedLabeledContent(localized("資料夾"), value: group)
                    }
                }
                .interfaceSectionSurface()

                Section {
                    Button {
                        UIPasteboard.general.string = currentSource.url
                    } label: {
                        Label(localized("複製訂閱 URL"), systemImage: "doc.on.doc")
                    }

                    if let url = currentSource.homepageLinkRoute?.url {
                        Button {
                            UIApplication.shared.open(url) { accepted in
                                if !accepted { RSSLinkRoute.logUnhandled(url) }
                            }
                        } label: {
                            Label(localized("開啟首頁"), systemImage: "safari")
                        }
                    }
                }
                .interfaceSectionSurface()
            }
            .softScrollEdges()
            .navigationTitle(localized("取得資訊"))
            .toolbarTitleDisplayMode(.inline)
            .themedAppSurface(for: .rss)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button {
                        dismiss()
                    } label: {
                        Label(localized("完成"), systemImage: "checkmark")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel(localized("完成"))
                    .foregroundColor(DSColor.accent)
                }
            }
        }
    }
}

#Preview {
    NavigationStack { RSSListView() }
}

#Preview("Add Source") {
    AddRSSSourceSheet(isPresented: .constant(true), store: RSSStore.shared, gs: GlobalSettings.shared, folders: [])
}

#Preview("Add Folder") {
    AddRSSFolderSheet(isPresented: .constant(true), store: RSSStore.shared)
}

#Preview("Rename Folder") {
    RenameRSSFolderSheet(folder: RSSFolder(name: "Tech"), store: RSSStore.shared)
}

#Preview("Import Legado JSON") {
    ImportLegadoJSONURLSheet(isPresented: .constant(true), store: RSSStore.shared)
}

#Preview("Import OPML") {
    RSSOPMLImportSheet(isPresented: .constant(true), onFileCompletion: { _ in }, onDataImport: { _ in })
}

private struct RSSListTitle: ViewModifier {
    let isTabRoot: Bool
    func body(content: Content) -> some View {
        if isTabRoot {
            content.rootTabTitle(localized("訂閱"), onScroll: .minimizesBar)
        } else {
            content.navigationTitle(localized("RSS 訂閱")).toolbarTitleDisplayMode(.inline)
        }
    }
}

private struct RSSRootScrollAnchor: ViewModifier {
    let enabled: Bool
    func body(content: Content) -> some View {
        if enabled { content.rootTabTitleScrollAnchor() } else { content }
    }
}

#Preview("訂閱首頁與訂閱源搜尋") {
    RSSTabRoot()
}

struct RSSSourceSettingsRoute: Hashable, Identifiable { let id: String }
