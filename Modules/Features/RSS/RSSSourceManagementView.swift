import SwiftUI

/// 普通源分组保留跨组勾选；结果页批选永远只作用于当前列表。
struct RSSSourceSelection {
    var ids: Set<String> = []
    mutating func retain(_ available: Set<String>) { ids.formIntersection(available) }
    mutating func toggleAll(_ visible: Set<String>, onlyPage: Bool = false) {
        if onlyPage { ids = ids == visible ? [] : visible }
        else if visible.isSubset(of: ids) { ids.subtract(visible) }
        else { ids.formUnion(visible) }
    }
    mutating func invert(_ visible: Set<String>, onlyPage: Bool = false) {
        if onlyPage { ids = visible.subtracting(ids) }
        else { ids.formSymmetricDifference(visible) }
    }
}

/// 原生 List 多选，沿用 RSSStore 的批量删除和请求失效合同。
struct RSSSourceManagementView: View {
    @ObservedObject var store: RSSStore
    @State private var selection = RSSSourceSelection()
    @State private var isSelecting = false
    @State private var showsMenuChooser = false
    @State private var menuSequence = DismissalSequencedPresentation<MenuAction>()
    @State private var group = RSSSourceBrowse.allGroups
    @State private var query = ""
    @State private var resultFilter: RSSManagementPages.Kind?
    @State private var pages = RSSManagementPages()
    @State private var appliedKey: ManagementKey?
    @State private var pendingDeletion: PendingDeletion?
    @State private var selectionInvalidated = false
    @State private var checker = RSSSourceHealthChecker()
    @State private var checkIDs: Set<String>?

    private var managementKey: ManagementKey {
        .init(revision: store.configurationRevision, group: group, query: query,
              isChecking: checker.isRunning, resultVersion: checker.resultVersion, revisions: store.requestRevisions)
    }
    private var isLoadingSources: Bool { appliedKey != managementKey }
    private var visiblePage: RSSManagementPages.Page {
        isLoadingSources ? .init() : pages.page(for: resultFilter)
    }

    private var selectedFolder: RSSFolder? {
        guard group.hasPrefix("folder:") else { return nil }
        let targetID = String(group.dropFirst("folder:".count))
        return store.folders.first { $0.id == targetID }
    }

    private var allSelectedAreDirectlyPrivate: Bool {
        let ids = selectedIDs
        guard !ids.isEmpty else { return false }
        let privateIDs = PrivacySettingsStore.shared.privateRSSSourceIDSet
        return ids.isSubset(of: privateIDs)
    }

    var body: some View {
        let privacy = PrivacySettingsStore.shared
        let _ = privacy.revision
        let visible = visiblePage
        List(selection: isSelecting ? $selection.ids : nil) {
            Section {
                RSSSourceGroupPicker(folders: store.orderedFolders(), selection: $group)
                    .selectionDisabled()
                if let folder = selectedFolder {
                    Toggle(localized("將此分類設為私密分組"), isOn: Binding(
                        get: { privacy.isRSSGroupPrivate(folder.name) },
                        set: { isPrivate in
                            Task {
                                await privacy.applyRSSGroupPrivate(isPrivate, groupName: folder.name, store: store)
                            }
                        }
                    ))
                    .selectionDisabled()
                    .accessibilityIdentifier("rss.manage.privateGroupToggle")
                }
                if !pages.byKind.isEmpty || resultFilter != nil {
                    resultPages.selectionDisabled()
                }
            }
            Section {
                ForEach(visible.rows) { source in
                    let isPrivate = privacy.isRSSSourcePrivate(source)
                    VStack(alignment: .leading, spacing: DSSpacing.xs) {
                        HStack(spacing: DSSpacing.xs) {
                            Text(source.name).font(DSFont.body).foregroundStyle(DSColor.textPrimary)
                            if isPrivate {
                                Image(systemName: "lock.fill")
                                    .font(DSFont.caption)
                                    .foregroundStyle(DSColor.textSecondary)
                                    .accessibilityHidden(true)
                            }
                        }
                        Text(source.sourceGroup ?? localized("未分類"))
                            .font(DSFont.caption).foregroundStyle(DSColor.textSecondary)
                        if pages.verifiedIDs.contains(source.id), let result = checker.results[source.id] {
                            Text(result.title).font(DSFont.caption).foregroundStyle(DSColor.textSecondary)
                        }
                    }
                    .tag(source.id)
                    .accessibilityIdentifier("rss.manage.source.\(source.id)")
                    .accessibilityValue(isPrivate ? localized("私密") : "")
                }
            } footer: {
                if selectionInvalidated {
                    Text(localized("列表已變更，請重新選取")).dsSectionFooter()
                }
                if isSelecting && resultFilter == nil {
                    Text(localized("全選只選取目前列表；跨分類選取會保留。")).dsSectionFooter()
                } else if resultFilter?.isFailure == true {
                    Text(localized("一次驗證失敗不代表永久失效。")).dsSectionFooter()
                }
                Text(localized("驗證結果只在本次管理頁面保留，不會自動停用或刪除源。"))
                    .dsSectionFooter()
            }
        }
        .overlay {
            if isLoadingSources {
                ProgressView().accessibilityLabel(localized("載入中…"))
            } else if visible.rows.isEmpty {
                ContentUnavailableView(
                    localized(resultFilter == nil ? "沒有訂閱源" : "沒有符合篩選的來源配置"),
                    systemImage: "newspaper"
                )
                .allowsHitTesting(false)
            }
        }
        .listStyle(.insetGrouped)
        .environment(\.editMode, .constant(isSelecting ? .active : .inactive))
        .navigationTitle(isSelecting
            ? String(format: localized("已選 %d 個"), selection.ids.count)
            : localized("管理訂閱源"))
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .rss)
        .searchable(text: $query, prompt: localized("搜尋訂閱源"))
        .keepsToolbarWhileSearching(isSelecting)
        .hidesRootTabBar(isSelecting)
        .toolbar { managementToolbar }
        .safeAreaInset(edge: .bottom) {
            if checker.isRunning {
                HStack(spacing: DSSpacing.md) {
                    ProgressView(value: Double(checker.completed), total: Double(max(checker.total, 1))) {
                        Text(String(format: localized("已驗證 %1$d／%2$d"), checker.completed, checker.total))
                    }
                    Button(localized("取消驗證")) { checker.cancel() }
                }
                .padding(DSSpacing.lg)
                .background(.bar)
            }
        }
        .sheet(isPresented: $showsMenuChooser, onDismiss: {
            if let action = menuSequence.consumeAfterDismissal() { perform(action) }
        }) {
            AdaptiveSheetContainer(maxWidth: DSLayout.readableCompactWidth) {
                DismissalSequencedActionChooser(title: localized("更多"), actions: menuActions) {
                    menuSequence.select($0)
                }
            }
        }
        .alert(localized("刪除訂閱源"), isPresented: Binding(get: { pendingDeletion != nil }, set: { if !$0 { pendingDeletion = nil } })) {
            Button(localized("刪除"), role: .destructive, action: deleteSelected)
            Button(localized("取消"), role: .cancel) { pendingDeletion = nil }
        } message: {
            Text(String(format: localized("確定刪除選取的 %d 個訂閱源及其文章、收藏和閱讀狀態嗎？此操作無法復原。"), pendingDeletion?.ids.count ?? 0))
        }
        .alert(localized("驗證活性"), isPresented: Binding(get: { checkIDs != nil }, set: { if !$0 { checkIDs = nil } })) {
            Button(localized("開始驗證")) {
                let ids = checkIDs ?? []
                checkIDs = nil
                if resultFilter != nil {
                    selection.ids = []
                    resultFilter = nil
                }
                selectionInvalidated = false
                let privacy = PrivacySettingsStore.shared
                let unlockedSources = store.sources.filter { ids.contains($0.id) && !privacy.isRSSSourceLocked($0) }
                checker.start(sources: unlockedSources, owner: store)
            }
            Button(localized("取消"), role: .cancel) { checkIDs = nil }
        } message: {
            Text(String(format: localized("%d 個訂閱源"), checkIDs?.count ?? 0))
            Text(localized("驗證會請求各源的啟動頁或首個分類列表，不抓取文章正文或載入媒體子資源。源腳本可能更新登入或變數；空列表和需互動會分開標示，網頁可達不代表影片可播。"))
        }
        .task(id: managementKey) { await rebuildPages(for: managementKey) }
        .onChange(of: store.folders) { _, folders in
            if group != RSSSourceBrowse.allGroups && group != RSSSourceBrowse.ungrouped,
               !folders.contains(where: { RSSSourceBrowse.folder($0.id) == group }) { group = RSSSourceBrowse.allGroups }
        }
        .onDisappear { checker.cancel() }
    }

    private var selectedIDs: Set<String> {
        resultFilter == nil ? selection.ids : selection.ids.intersection(visiblePage.ids)
    }

    private var checkTargets: Set<String> { isSelecting ? selectedIDs : visiblePage.ids }

    private func endSelection() {
        isSelecting = false
        selection.ids.removeAll()
        selectionInvalidated = false
    }

    @ToolbarContentBuilder private var managementToolbar: some ToolbarContent {
        if isSelecting {
            ToolbarItem(placement: .topBarTrailing) {
                let visible = visiblePage.ids
                Button(localized(!visible.isEmpty && visible.isSubset(of: selection.ids) ? "全不選" : "全選")) {
                    selection.toggleAll(visiblePage.ids, onlyPage: resultFilter != nil)
                    selectionInvalidated = false
                }
                .disabled(visible.isEmpty)
                .accessibilityIdentifier("rss.manage.selectAll")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: endSelection) {
                    Label(localized("完成"), systemImage: "checkmark")
                }
                .accessibilityIdentifier("rss.manage.done")
            }
            ToolbarItemGroup(placement: .bottomBar) {
                Button(role: .destructive) {
                    let ids = selectedIDs
                    guard !isLoadingSources, !ids.isEmpty else { return }
                    pendingDeletion = .init(ids: ids, resultFilter: resultFilter, key: resultFilter == nil ? nil : managementKey)
                } label: {
                    Label(localized("刪除"), systemImage: "trash")
                }
                .disabled(isLoadingSources || selectedIDs.isEmpty)
                .accessibilityIdentifier("rss.manage.delete")
                Spacer()
                Button(localized("反選")) {
                    guard !isLoadingSources else { return }
                    selection.invert(visiblePage.ids, onlyPage: resultFilter != nil)
                    selectionInvalidated = false
                }
                .disabled(visiblePage.rows.isEmpty)
                .accessibilityIdentifier("rss.manage.invertSelection")
                Spacer()
                moreMenu.disabled(isLoadingSources || selectedIDs.isEmpty)
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) { moreMenu }
        }
    }

    private enum MenuAction: String {
        case select, check, togglePrivate
    }

    private var menuActions: [DismissalSequencedAction<MenuAction>] {
        let check = DismissalSequencedAction(
            route: MenuAction.check, title: localized("驗證活性"), systemImage: "stethoscope",
            isEnabled: !checker.isRunning && !isLoadingSources && !checkTargets.isEmpty)
        if isSelecting {
            let isPrivate = allSelectedAreDirectlyPrivate
            return [
                check,
                .init(route: .togglePrivate, title: localized(isPrivate ? "取消私密" : "設為私密"),
                      systemImage: isPrivate ? "lock.open" : "lock.fill", isEnabled: !selectedIDs.isEmpty)
            ]
        }
        return [
            .init(route: .select, title: localized("選取"), systemImage: "checkmark.circle",
                  isEnabled: !pages.libraryIDs.isEmpty),
            check
        ]
    }

    private var moreMenu: some View {
        Group {
            if MenuModalPresentationPolicy.requiresDismissalSequencedChooser {
                Button {
                    menuSequence.cancel()
                    showsMenuChooser = true
                } label: {
                    Image(systemName: "ellipsis")
                }
            } else {
                Menu {
                    ForEach(menuActions) { action in
                        Button { perform(action.route) } label: {
                            Label(action.title, systemImage: action.systemImage)
                        }
                        .disabled(!action.isEnabled)
                        .accessibilityIdentifier("rss.manage.\(action.route.rawValue)")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
            }
        }
        .accessibilityLabel(localized("更多"))
        .accessibilityIdentifier("rss.manage.more")
    }

    private func perform(_ action: MenuAction) {
        guard !isLoadingSources else { return }
        switch action {
        case .select:
            isSelecting = true
        case .check:
            // 选择为空时不能退回整页测活。确认前冻结范围，启动时再次检查隐私锁。
            guard !checker.isRunning else { return }
            let targets = checkTargets
            let privacy = PrivacySettingsStore.shared
            let ids = Set(store.sources.lazy.filter {
                targets.contains($0.id) && !privacy.isRSSSourceLocked($0)
            }.map(\.id))
            if !ids.isEmpty { checkIDs = ids }
        case .togglePrivate:
            let ids = Array(selectedIDs)
            guard !ids.isEmpty else { return }
            let nextPrivate = !allSelectedAreDirectlyPrivate
            Task {
                await PrivacySettingsStore.shared.applyRSSSourcesPrivate(nextPrivate, sourceIDs: ids, store: store)
            }
        }
    }

    private var resultPages: some View {
        var visibleKinds = Set(pages.byKind.keys)
        if let resultFilter { visibleKinds.insert(resultFilter) }
        let kinds = RSSManagementPages.Kind.ordered(visibleKinds)
        return ScrollView(.horizontal) {
            HStack(spacing: DSSpacing.sm) {
                resultButton(nil, title: localized("全部"))
                ForEach(kinds, id: \.self) { kind in
                    resultButton(kind, title: kind.title)
                }
            }
            .padding(.vertical, DSSpacing.xs)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
        .disabled(isLoadingSources || checker.isRunning)
    }

    @ViewBuilder private func resultButton(_ kind: RSSManagementPages.Kind?, title: String) -> some View {
        let selected = resultFilter == kind
        let button = Button {
            guard !selected, !isLoadingSources, !checker.isRunning else { return }
            selection.ids = []
            selectionInvalidated = false
            resultFilter = kind
        } label: {
            HStack(spacing: DSSpacing.xs) {
                if selected {
                    Image(systemName: "checkmark").accessibilityHidden(true)
                }
                Text("\(title) \(pages.page(for: kind).rows.count)")
                    .monospacedDigit()
            }
            .font(DSFont.subheadline)
        }
        .accessibilityIdentifier("rss.manage.health.\(kind?.identifier ?? "all")")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        if selected { button.buttonStyle(.onAccentProminent) }
        else { button.buttonStyle(.bordered) }
    }

    private func deleteSelected() {
        guard let pendingDeletion else { return }
        self.pendingDeletion = nil
        // 确认期间若已换页、重查或改配置，原结果不得再驱动删除。
        if let key = pendingDeletion.key, key != managementKey || pendingDeletion.resultFilter != resultFilter {
            selection.ids = []
            selectionInvalidated = true
            return
        }
        store.removeSources(ids: Array(pendingDeletion.ids))
        selection.ids.subtract(pendingDeletion.ids)
    }

    private func rebuildPages(for key: ManagementKey) async {
        guard appliedKey != key else { return }
        let sources = store.sources, folders = store.folders
        let scoped = await Task.detached(priority: .userInitiated) {
            RSSSourceBrowse.sources(sources, folders: folders, group: key.group, query: key.query)
        }.value
        guard !Task.isCancelled, key == managementKey else { return }
        let groups = if let revisions = key.revisions {
            await checker.selectionGroups(in: scoped, revisions: revisions)
        } else { [RSSSourceHealthChecker.SelectionGroup]() }
        let value = await Task.detached(priority: .userInitiated) {
            RSSManagementPages.make(library: sources, scoped: scoped, groups: groups)
        }.value
        guard !Task.isCancelled, key == managementKey else { return }
        if appliedKey?.revision != key.revision { checker.retainResults(for: sources) }
        pages = value
        selection.retain(resultFilter == nil ? value.libraryIDs : value.page(for: resultFilter).ids)
        if value.libraryIDs.isEmpty { endSelection() }
        appliedKey = key
    }

    private struct ManagementKey: Equatable, Sendable {
        let revision: UInt64
        let group: String
        let query: String
        let isChecking: Bool
        let resultVersion: UInt64
        let revisions: RSSStore.RequestRevisions?
    }

    private struct PendingDeletion {
        let ids: Set<String>
        let resultFilter: RSSManagementPages.Kind?
        let key: ManagementKey?
    }
}

/// 展示用行和页内索引从当前分组与搜索范围生成；检查结果仍由 checker 持有。
private struct RSSManagementPages: Sendable {
    typealias Kind = RSSSourceHealthChecker.Outcome.Kind

    struct Page: Sendable {
        var rows: [RSSSource] = []
        var ids: Set<String> = []
    }
    var libraryIDs: Set<String> = []
    var verifiedIDs: Set<String> = []
    var all = Page()
    var byKind: [Kind: Page] = [:]

    func page(for kind: Kind?) -> Page {
        if let kind { return byKind[kind] ?? .init() }
        return all
    }

    nonisolated static func make(library: [RSSSource], scoped: [RSSSource], groups: [RSSSourceHealthChecker.SelectionGroup]) -> Self {
        SourcePerfTrace.span("rss.management.pages", "main=\(Thread.isMainThread) sources=\(scoped.count)") {
            var value = Self(libraryIDs: Set(library.map(\.id)))
            var kindByID: [String: Kind] = [:]
            for group in groups {
                value.byKind[group.kind] = Page(ids: group.sourceIDs)
                for id in group.sourceIDs { kindByID[id] = group.kind }
            }
            for source in scoped {
                value.all.rows.append(source)
                value.all.ids.insert(source.id)
                if let kind = kindByID[source.id] {
                    value.verifiedIDs.insert(source.id)
                    value.byKind[kind]?.rows.append(source)
                }
            }
            return value
        }
    }
}

#Preview("订阅源浏览与测活") {
    NavigationStack { RSSSourceManagementView(store: RSSStore.shared) }
}
