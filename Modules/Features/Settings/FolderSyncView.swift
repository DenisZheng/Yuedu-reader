import SwiftUI
import UniformTypeIdentifiers

/// An explicit Files-folder backup and recovery flow. File-provider transfers
/// happen outside the app; a local publication receipt never promises upload.
@MainActor
struct FolderSyncView: View {
    @EnvironmentObject private var store: BookStore
    @State private var session = FolderSyncSession.shared
    @State private var candidates: [Candidate] = []
    @State private var selectedBookIDs: Set<UUID> = []
    @State private var selectionGeneration: UUID?
    @State private var pickerGeneration: UUID?
    @State private var showingPicker = false
    @State private var showingPickerError = false
    @State private var showingForgetConfirmation = false
    @State private var forgetGeneration: UUID?
    @State private var snapshotToRestore: RestoreIntent?
    @State private var showingRestoreConfirmation = false
    @State private var publicationToAbandon: PublicationIntent?
    @State private var showingAbandonConfirmation = false
    @State private var actionInFlight = false

    private struct RestoreIntent {
        let snapshot: FolderSyncManifest
        let generation: UUID
        let legacyFiles: [UUID: String]

        var unverifiedTitles: String {
            snapshot.books.filter { legacyFiles[$0.id] != nil }.map(\.title).joined(separator: "、")
        }
    }

    private struct PublicationIntent {
        let id: UUID
        let generation: UUID
    }

    private struct Candidate: Identifiable {
        let id: UUID
        let title: String
        let author: String
    }

    private var isBusy: Bool { actionInFlight || session.isBusy }

    /// Newer/incomplete/unavailable folders are never valid new-write targets.
    private var canUseSnapshots: Bool {
        guard session.isBound, !isBusy, session.pendingCount == 0, session.pendingPublishedID == nil, !session.hasNewerFormat else { return false }
        switch session.status {
        case .ready, .published, .restored: return true
        default: return false
        }
    }

    private var canRestoreSnapshot: Bool {
        guard session.isBound, !isBusy else { return false }
        switch session.status {
        case .ready, .published, .publishedRefreshFailed, .restored, .newerFormat, .pending: return true
        default: return false
        }
    }

    var body: some View {
        Form {
            authorizationSection
            statusSection
            exportSection
            snapshotsSection
            if !session.lastRestore.isEmpty {
                receiptsSection
            }
        }
        .softScrollEdges()
        .navigationTitle(localized("iCloud Drive 資料夾同步"))
        .toolbarTitleDisplayMode(.inline)
        .themedAppSurface(for: .settings)
        .disabled(isBusy)
        .navigationBarBackButtonHidden(isBusy)
        .interactiveDismissDisabled(isBusy)
        .task {
            reloadBooks()
            if session.isBound {
                await session.refresh()
            }
        }
        .onChange(of: session.bindingGeneration) { _, _ in
            selectedBookIDs.removeAll()
            selectionGeneration = nil
            pickerGeneration = nil
            forgetGeneration = nil
            showingForgetConfirmation = false
            snapshotToRestore = nil
            showingRestoreConfirmation = false
            publicationToAbandon = nil
            showingAbandonConfirmation = false
        }
        // A folder picker is intentionally separate from DocumentCopyPicker:
        // selecting an in-place external directory grants a security-scoped URL.
        .fileImporter(isPresented: $showingPicker, allowedContentTypes: [.folder]) { result in
            guard let generation = pickerGeneration, generation == session.bindingGeneration else { return }
            pickerGeneration = nil
            switch result {
            case .success(let url):
                do {
                    // Persist the grant while still inside the picker callback.
                    let bookmark = try FolderSyncSession.bookmark(for: url)
                    let label = url.lastPathComponent
                    perform { await session.bind(bookmark: bookmark, label: label, expectedGeneration: generation) }
                } catch {
                    showingPickerError = true
                }
            case .failure(let error):
                if (error as NSError).domain != NSCocoaErrorDomain ||
                    (error as NSError).code != NSUserCancelledError {
                    showingPickerError = true
                }
            }
        }
        .alert(localized("無法取得資料夾權限"), isPresented: $showingPickerError) {
            Button(localized("確定"), role: .cancel) {}
        } message: {
            Text(localized("請在檔案 App 重新選擇可讀寫的資料夾。"))
        }
        .confirmationDialog(
            localized("取消此裝置的資料夾授權？"),
            isPresented: $showingForgetConfirmation,
            titleVisibility: .visible,
            presenting: forgetGeneration
        ) { generation in
            Button(localized("取消授權"), role: .destructive) { session.forget(expectedGeneration: generation) }
            Button(localized("取消"), role: .cancel) {}
        } message: { _ in
            Text(localized("僅移除此裝置的授權記錄，不刪除任何本機或雲端檔案。"))
        }
        .confirmationDialog(
            localized("停止等待這筆快照？"),
            isPresented: $showingAbandonConfirmation,
            titleVisibility: .visible,
            presenting: publicationToAbandon
        ) { intent in
            Button(localized("停止等待快照"), role: .destructive) {
                session.abandonPublication(id: intent.id, expectedGeneration: intent.generation)
            }
            Button(localized("取消"), role: .cancel) { publicationToAbandon = nil }
        } message: { _ in
            Text(localized("僅在確認已改選新的專用資料夾時停止等待；原快照仍可能存在，若重新在同一資料夾匯出可能產生重複快照。"))
        }
        .confirmationDialog(
            snapshotToRestore?.legacyFiles.isEmpty == false ? localized("請先確認 EPUB 版本相同。") : localized("還原所選快照？"),
            isPresented: $showingRestoreConfirmation,
            titleVisibility: .visible,
            presenting: snapshotToRestore
        ) { intent in
            Button(intent.legacyFiles.isEmpty ? localized("還原並保留本機進度") : localized("確認版本相同，保留本機進度")) {
                restore(intent, replacePosition: false)
            }
            Button(intent.legacyFiles.isEmpty ? localized("以快照進度取代本機進度") : localized("確認版本相同，使用快照進度"), role: .destructive) {
                restore(intent, replacePosition: true)
            }
            Button(localized("取消"), role: .cancel) { snapshotToRestore = nil }
        } message: { intent in
            if intent.legacyFiles.isEmpty {
                Text(localized("兩種方式都新增缺少的書籍，且不覆蓋本機正文。EPUB 可取代相容且未開啟的本機進度；TXT 只接受具驗證資料且尚無本機進度的書籍，首次開書再確認位置。"))
            } else {
                Text(localized("備份缺少檔案校驗資料。版本不同可能讓書籤和批註指向錯誤段落。") + "\n" + intent.unverifiedTitles)
            }
        }
    }

    private var authorizationSection: some View {
        let generation = session.bindingGeneration
        return Section {
            SettingsValueLabel(
                title: localized("資料夾授權"),
                systemImage: "folder",
                value: session.isBound ? (session.folderLabel ?? localized("已設定")) : localized("未設定")
            )
            Button {
                guard generation == session.bindingGeneration else { return }
                pickerGeneration = generation
                showingPicker = true
            } label: {
                SettingsRowLabel(
                    session.isBound ? localized("重新選擇資料夾") : localized("選擇同步資料夾"),
                    systemImage: "folder.badge.plus",
                    role: .action
                )
            }
            .accessibilityIdentifier("folderSync.chooseFolder")
            if session.isBound {
                Button(role: .destructive) {
                    guard generation == session.bindingGeneration else { return }
                    forgetGeneration = generation
                    showingForgetConfirmation = true
                } label: {
                    SettingsRowLabel(
                        localized("取消授權"),
                        systemImage: "folder.badge.minus",
                        role: .destructive
                    )
                }
                .accessibilityIdentifier("folderSync.forgetFolder")
            }
        } header: {
            Text(localized("資料夾授權"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("在檔案 App 選擇專用的 iCloud Drive 或本機資料夾。App 只使用檔案授權；iCloud Drive 的跨裝置傳輸由系統處理。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
    }

    private var statusSection: some View {
        let generation = session.bindingGeneration
        return Section {
            if isBusy {
                ProgressView(localized("正在處理檔案"))
            } else {
                ThemedLabeledContent(localized("狀態"), value: statusText)
            }
            if session.pendingCount > 0 {
                ThemedLabeledContent(
                    localized("待完成的快照"),
                    value: String(session.pendingCount)
                )
            }
            if session.draftCount > 0 {
                ThemedLabeledContent(
                    localized("未提交的快照草稿（不影響新匯出）"),
                    value: String(session.draftCount)
                )
            }
            if let id = session.pendingPublishedID {
                Text(id.uuidString)
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.textSecondary)
                    .textSelection(.enabled)
                Button(role: .destructive) {
                    guard generation == session.bindingGeneration else { return }
                    publicationToAbandon = PublicationIntent(id: id, generation: generation)
                    showingAbandonConfirmation = true
                } label: {
                    SettingsRowLabel(localized("停止等待快照"), systemImage: "exclamationmark.circle", role: .destructive)
                }
                .disabled(!session.isBound)
                .accessibilityIdentifier("folderSync.abandonPublication")
            }
            if session.pendingCount > 0 || session.pendingPublishedID != nil {
                Text(localized("若長時間無法整理，請選擇新的專用資料夾，原資料夾不會被刪除。"))
                    .font(DSFont.caption)
                    .foregroundStyle(DSColor.textSecondary)
            }
            Button {
                perform { await session.refresh() }
            } label: {
                SettingsRowLabel(
                    localized("重新整理快照"),
                    systemImage: "arrow.clockwise",
                    role: .action
                )
            }
            .disabled(!session.isBound)
            .accessibilityIdentifier("folderSync.refresh")
        }
        .interfaceSectionSurface()
    }

    private var exportSection: some View {
        let generation = session.bindingGeneration
        return Section {
            if candidates.isEmpty {
                ContentUnavailableView {
                    UnavailableLabel(localized("沒有可匯出的本機書籍"), systemImage: "books.vertical")
                }
            } else {
                HStack {
                    Text(String(format: localized("已選擇 %d 本（最多 %d 本）"), selectedBookIDs.count, FolderSyncDisk.maxBooks))
                        .foregroundStyle(DSColor.textSecondary)
                    Spacer()
                    Button {
                        guard session.isBound, generation == session.bindingGeneration else { return }
                        prepareSelection(for: generation)
                        if selectedBookIDs.isEmpty {
                            selectedBookIDs = Set(candidates.prefix(FolderSyncDisk.maxBooks).map(\.id))
                        } else {
                            selectedBookIDs.removeAll()
                        }
                    } label: {
                        Text(bulkSelectionTitle)
                    }
                    .buttonStyle(.borderless)
                    .disabled(!session.isBound)
                }
                ForEach(candidates) { candidate in
                    Toggle(isOn: Binding(
                        get: { selectionGeneration == generation && selectedBookIDs.contains(candidate.id) },
                        set: { selected in
                            guard session.isBound, generation == session.bindingGeneration else { return }
                            prepareSelection(for: generation)
                            if selected {
                                selectedBookIDs.insert(candidate.id)
                            } else {
                                selectedBookIDs.remove(candidate.id)
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: DSSpacing.xs) {
                            Text(candidate.title)
                                .foregroundStyle(DSColor.textPrimary)
                            if !candidate.author.isEmpty {
                                Text(candidate.author)
                                    .font(DSFont.caption)
                                    .foregroundStyle(DSColor.textSecondary)
                            }
                        }
                    }
                    .disabled(!session.isBound || (selectedBookIDs.count >= FolderSyncDisk.maxBooks && !selectedBookIDs.contains(candidate.id)))
                }
                Button {
                    guard selectionGeneration == generation, generation == session.bindingGeneration else { return }
                    let ids = candidates.map(\.id).filter { selectedBookIDs.contains($0) }
                    perform { await session.export(bookIDs: ids, store: store, expectedGeneration: generation) }
                } label: {
                    SettingsRowLabel(
                        localized("匯出書籍快照"),
                        systemImage: "square.and.arrow.up",
                        role: .action
                    )
                }
                .disabled(!canUseSnapshots || selectionGeneration != generation || selectedBookIDs.isEmpty)
                .accessibilityIdentifier("folderSync.export")
            }
        } header: {
            Text(localized("手動匯出"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("匯出所選本機 TXT、EPUB 原檔、基本書目及閱讀進度，每次最多 2 GiB。TXT 只支援具有實際章節定位證明的進度；不包含登入資料、書源和 RSS，檔案未另外加密。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
    }

    private var bulkSelectionTitle: String {
        if !selectedBookIDs.isEmpty {
            return localized("取消全選")
        }
        if candidates.count > FolderSyncDisk.maxBooks {
            return String(format: localized("選擇前 %d 本"), FolderSyncDisk.maxBooks)
        }
        return localized("全選")
    }

    private var snapshotsSection: some View {
        let generation = session.bindingGeneration
        return Section {
            if session.snapshots.isEmpty {
                ContentUnavailableView {
                    UnavailableLabel(
                        session.isBound && canUseSnapshots
                            ? localized("目前沒有可用快照")
                            : localized("尚未確認可用快照"),
                        systemImage: "clock"
                    )
                }
            } else {
                ForEach(session.snapshots) { snapshot in
                    Button {
                        guard generation == session.bindingGeneration else { return }
                        perform {
                            let legacyFiles = await FolderSyncLibraryAdapter.unverifiedMissingEPUBs(
                                snapshot.books, records: store.readingBooks)
                            guard generation == session.bindingGeneration else { return }
                            snapshotToRestore = RestoreIntent(snapshot: snapshot, generation: generation, legacyFiles: legacyFiles)
                            showingRestoreConfirmation = true
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: DSSpacing.xs) {
                                Text(snapshot.created, format: .dateTime.year().month().day().hour().minute().second())
                                    .foregroundStyle(DSColor.textPrimary)
                                Text(String(format: localized("%d 本"), snapshot.books.count))
                                    .font(DSFont.caption)
                                    .foregroundStyle(DSColor.textSecondary)
                            }
                            Spacer()
                            Image(systemName: "square.and.arrow.down")
                                .foregroundStyle(DSColor.accent)
                                .accessibilityHidden(true)
                        }
                    }
                    .disabled(!canRestoreSnapshot)
                    .accessibilityHint(localized("還原快照"))
                    .accessibilityIdentifier("folderSync.restore.\(snapshot.id.uuidString)")
                }
            }
        } header: {
            Text(localized("快照與還原"))
                .foregroundStyle(DSColor.textSecondary)
        } footer: {
            Text(localized("這是獨立快照，不會自動合併或刪除資料；若有新快照尚未下載，請稍後重新整理。"))
                .dsSectionFooter()
        }
        .interfaceSectionSurface()
    }

    private var receiptsSection: some View {
        Section {
            // There is exactly one receipt per book in a validated snapshot.
            ForEach(session.lastRestore, id: \.book.id) { receipt in
                VStack(alignment: .leading, spacing: DSSpacing.xs) {
                    Text(receipt.book.title)
                        .foregroundStyle(DSColor.textPrimary)
                    if let result = receipt.result {
                        Text(contentText(result.content))
                            .foregroundStyle(DSColor.textSecondary)
                        Text(positionText(result.position))
                            .foregroundStyle(DSColor.textSecondary)
                    } else {
                        Text(localized("還原失敗，請檢查後重試"))
                            .foregroundStyle(DSColor.destructive)
                    }
                }
                .font(DSFont.caption)
            }
        } header: {
            Text(localized("還原結果"))
                .foregroundStyle(DSColor.textSecondary)
        }
        .interfaceSectionSurface()
    }

    private var statusText: String {
        switch session.status {
        case .idle: return localized("尚未讀取資料夾")
        case .ready: return localized("資料夾可用")
        case .published: return localized("快照已寫入資料夾，尚未確認跨裝置傳輸")
        case .publishedRefreshFailed: return localized("快照已在本機建立，但尚未確認清單，請先重新整理，勿重複匯出。")
        case .restored: return localized("還原處理結束，請查看逐本結果")
        case .permissionRequired: return localized("無法取得資料夾權限")
        case .newerFormat: return localized("此資料夾由較新版本寫入")
        case .pending: return localized("快照尚未就緒，請稍後重試")
        case .failed: return localized("檔案處理失敗，請檢查後重試")
        }
    }

    private func contentText(_ receipt: FolderSyncContentReceipt) -> String {
        switch receipt {
        case .imported: return localized("書籍：已匯入")
        case .alreadyMatching: return localized("書籍：本機內容一致")
        case .conflict: return localized("書籍：內容衝突，保留本機")
        }
    }

    private func positionText(_ receipt: FolderSyncPositionReceipt) -> String {
        switch receipt {
        case .none: return localized("進度：沒有可還原紀錄")
        case .applied: return localized("進度：已還原")
        case .alreadyMatching: return localized("進度：本機紀錄一致")
        case .conflict: return localized("進度：衝突，保留本機")
        case .incompatibleVersion: return localized("進度：版本不相容，未還原")
        case .txtCoordinatesUnverified: return localized("進度：TXT 章節定位無法驗證，保留快照及本機進度")
        case .txtVerificationPending: return localized("進度：等待首次開書核對 TXT 章節定位，尚未還原")
        case .activeReader: return localized("進度：書籍仍在閱讀或儲存進度，請關閉後重試")
        case .writeFailed: return localized("進度：儲存失敗，未確認還原")
        }
    }

    private func restore(_ intent: RestoreIntent, replacePosition: Bool) {
        snapshotToRestore = nil
        perform {
            await session.restore(snapshot: intent.snapshot, store: store, replacePosition: replacePosition,
                                  confirmedLegacyFiles: intent.legacyFiles,
                                  expectedGeneration: intent.generation)
            reloadBooks()
        }
    }

    private func prepareSelection(for generation: UUID) {
        if selectionGeneration != generation {
            selectedBookIDs.removeAll()
            selectionGeneration = generation
        }
    }

    private func reloadBooks() {
        candidates = store.books.compactMap { book in
            guard FolderSyncLibraryAdapter.supports(book) else { return nil }
            return Candidate(id: book.id, title: book.title, author: book.author)
        }
        selectedBookIDs.formIntersection(candidates.map(\.id))
    }

    private func perform(_ action: @escaping @MainActor () async -> Void) {
        guard !isBusy else { return }
        actionInFlight = true
        Task {
            defer { actionInFlight = false }
            await action()
        }
    }
}

#Preview {
    NavigationStack {
        FolderSyncView()
            .environmentObject(BookStore())
    }
}
