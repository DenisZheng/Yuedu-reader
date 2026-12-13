import SwiftUI
import UIKit

// MARK: - Idle content

/// 搜索框为空时显示最近搜索／最近阅读；没有记录才显示提示，不依赖焦点。
/// iPadOS26起，空搜索框激活时会把列表触摸先当作结束搜索，旧条件让条目随之消失。
/// 静置列表可一次点开；已激活时首触仍由系统结束搜索，保留列表供下一次点击。
/// Fork搜索是推入页，不引入上游搜索Tab专用的根标题滚动锚点。
struct SearchIdleContent<Hint: View>: View {
    let isQueryEmpty: Bool
    let onSearch: (String) -> Void
    let onOpenBook: (ReadingBook) -> Void
    let hint: Hint

    @EnvironmentObject private var bookStore: BookStore
    @AppStorage(RecentSearchQueries.storageKey) private var recentQueries = RecentSearchQueries()
    @AppStorage(RecentReadingSelection.clearedAtStorageKey) private var readingClearedAt: Double = 0
    @AppStorage(OffShelfReadRecords.storageKey) private var offShelfReads = OffShelfReadRecords()
    private var privacy = PrivacySettingsStore.shared
    @State private var visibleBooks: [RecentReadingSelection.Entry] = []

    private struct RecentBooksKey: Equatable {
        let isQueryEmpty: Bool
        let showRecentReading: Bool
        let shelfRevision: UInt64
        let records: [OffShelfReadRecords.Record]
        let clearedAt: Double
        let privacyRevision: UInt64
    }

    init(
        isQueryEmpty: Bool,
        onSearch: @escaping (String) -> Void,
        onOpenBook: @escaping (ReadingBook) -> Void,
        @ViewBuilder hint: () -> Hint
    ) {
        self.isQueryEmpty = isQueryEmpty
        self.onSearch = onSearch
        self.onOpenBook = onOpenBook
        self.hint = hint()
    }

    var body: some View {
        let _ = privacy.revision
        let booksKey = RecentBooksKey(
            isQueryEmpty: isQueryEmpty,
            showRecentReading: privacy.showRecentReading,
            shelfRevision: bookStore.mutationRevision,
            records: offShelfReads.records,
            clearedAt: readingClearedAt,
            privacyRevision: privacy.revision
        )
        Group {
            if isQueryEmpty {
                let queries = privacy.showRecentSearches
                    ? recentQueries.visibleQueries(hiding: privacy.hiddenSearchQueryKeySet)
                    : []
                let books = privacy.showRecentReading ? visibleBooks : []
                if queries.isEmpty, books.isEmpty {
                    hint
                } else {
                    SearchRecentsList(
                        queries: queries,
                        books: books,
                        onSearch: onSearch,
                        onRemoveQuery: { query in
                            recentQueries = recentQueries.removing(query)
                        },
                        onHideQuery: { query in
                            recentQueries = recentQueries.removing(query)
                            privacy.hideSearchQuery(query)
                        },
                        onClearQueries: { recentQueries = RecentSearchQueries() },
                        onOpenBook: onOpenBook,
                        onRemoveBook: { entry in
                            switch entry {
                            case .shelf(let book):
                                privacy.dismissRecentWork(title: book.title, author: book.author)
                            case .record(let record):
                                offShelfReads = offShelfReads.removing(title: record.title, author: record.author)
                            }
                        },
                        onHideBook: { entry in
                            privacy.hideWork(title: entry.title, author: entry.author)
                            offShelfReads = offShelfReads.removing(title: entry.title, author: entry.author)
                        },
                        onClearBooks: { readingClearedAt = Date().timeIntervalSinceReferenceDate }
                    )
                }
            } else {
                hint
            }
        }
        .task(id: booksKey) {
            guard booksKey.isQueryEmpty, booksKey.showRecentReading else {
                visibleBooks = []
                return
            }
            let shelf = bookStore.books
            let records = booksKey.records
            let clearedAt = RecentReadingSelection.clearedAt(storedValue: booksKey.clearedAt)
            let snapshot = privacy.bookPrivacySnapshot
            let bookSources = BookSourceStore.shared.sources
            let derived = await Task.detached(priority: .userInitiated) {
                SourcePerfTrace.span("search.recentReading.filter", "main=\(Thread.isMainThread) books=\(shelf.count)") {
                    let sourcesByID = Dictionary(bookSources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    let excludedShelfIDs = Set(shelf.compactMap { book -> UUID? in
                        snapshot.isBookHidden(book, sourcesByID: sourcesByID) ? book.id : nil
                    })
                    let excludedSourceURLs = snapshot.effectivePrivateSourceURLs(in: bookSources)
                    return RecentReadingSelection.entries(
                        shelf: shelf,
                        records: records,
                        clearedAt: clearedAt,
                        hiddenWorkKeys: snapshot.hiddenWorkKeys,
                        dismissedAt: snapshot.dismissedRecentReadingAt,
                        excludedShelfBookIDs: excludedShelfIDs,
                        excludedSourceKeys: excludedSourceURLs,
                        excludedSourceGroupKeys: snapshot.privateBookSourceGroupKeys
                    )
                }
            }.value
            guard !Task.isCancelled else { return }
            visibleBooks = derived
        }
    }
}

// MARK: - Lists

/// 最近搜索 and 最近閱讀 laid out as Apple Books' search lays out Recently Searched and
/// Recently Viewed: each under a bold serif title with 清除 beside it and a rule under
/// both; a past search is a magnifying glass and its words, a book is a search-list row.
/// A tap runs the search again, or opens a shelf book where it was left; a book read
/// without being shelved is searched for by name, as legado opens such a record.
private struct SearchRecentsList: View {
    let queries: [String]
    let books: [RecentReadingSelection.Entry]
    let onSearch: (String) -> Void
    let onRemoveQuery: (String) -> Void
    let onHideQuery: (String) -> Void
    let onClearQueries: () -> Void
    let onOpenBook: (ReadingBook) -> Void
    let onRemoveBook: (RecentReadingSelection.Entry) -> Void
    let onHideBook: (RecentReadingSelection.Entry) -> Void
    let onClearBooks: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // Plain rows, no `Section`: on iOS 26 a list section adds a gap above itself
        // and a rule of its own over the first row, which Apple Books' lists do not have.
        // Each head is a row with no rule above it; the only rules are the ones under
        // the heads and between the rows.
        List {
            if !queries.isEmpty {
                SearchRecentsHeader(
                    title: localized("最近搜索"),
                    clearAccessibilityLabel: localized("清除最近搜索"),
                    onClear: onClearQueries
                )
                .searchRecentsRow()
                .listRowSeparator(.hidden, edges: .top)

                ForEach(queries, id: \.self) { query in
                    Button {
                        searchAgain(query)
                    } label: {
                        RecentQueryLabel(query: query)
                    }
                    .accessibilityHint(localized("搜索"))
                    .searchRecentsRow()
                    .listRowSeparator(query == queries.last ? .hidden : .visible, edges: .bottom)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        Button(role: .destructive) {
                            onRemoveQuery(query)
                        } label: {
                            Label(localized("移除"), systemImage: "trash")
                        }
                    }
                    .contextMenu {
                        Button {
                            searchAgain(query)
                        } label: {
                            Label(localized("重新搜尋"), systemImage: "magnifyingglass")
                        }
                        Button {
                            onRemoveQuery(query)
                        } label: {
                            Label(localized("從歷史紀錄移除"), systemImage: "minus.circle")
                        }
                        Button {
                            onHideQuery(query)
                        } label: {
                            Label(localized("不再顯示此搜尋詞"), systemImage: "eye.slash")
                        }
                    }
                }
            }

            if !books.isEmpty {
                SearchRecentsHeader(
                    title: localized("最近閱讀"),
                    clearAccessibilityLabel: localized("清除最近閱讀"),
                    onClear: onClearBooks
                )
                .searchRecentsRow()
                .listRowSeparator(.hidden, edges: .top)

                ForEach(books) { entry in
                    bookRow(entry)
                        .searchRecentsRow()
                        .listRowSeparator(entry.id == books.last?.id ? .hidden : .visible, edges: .bottom)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button(role: .destructive) {
                                onRemoveBook(entry)
                            } label: {
                                Label(localized("移除"), systemImage: "minus.circle")
                            }
                        }
                        .contextMenu {
                            Button {
                                reopen(entry)
                            } label: {
                                Label(localized("重新開啟"), systemImage: "arrow.up.forward.app")
                            }
                            Button {
                                onRemoveBook(entry)
                            } label: {
                                Label(localized("從歷史紀錄移除"), systemImage: "minus.circle")
                            }
                            Button {
                                onHideBook(entry)
                            } label: {
                                Label(localized("始終隱藏此作品"), systemImage: "eye.slash")
                            }
                        }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .softScrollEdges()
    }

    private func reopen(_ entry: RecentReadingSelection.Entry) {
        switch entry {
        case .shelf(let book):
            onOpenBook(book)
        case .record(let record):
            searchAgain(record.title)
        }
    }

    @ViewBuilder
    private func bookRow(_ entry: RecentReadingSelection.Entry) -> some View {
        switch entry {
        case .shelf(let book):
            Button {
                onOpenBook(book)
            } label: {
                SearchBookListRow(content: SearchBookListRowContent(shelfBook: book)) {
                    BookshelfCoverStyle.artwork(
                        for: book,
                        colorScheme: colorScheme,
                        displaySize: CGSize(
                            width: DSLayout.searchListCoverWidth,
                            height: DSLayout.searchListCoverHeight
                        )
                    )
                }
            }
        case .record(let record):
            Button {
                searchAgain(record.title)
            } label: {
                SearchBookListRow(content: SearchBookListRowContent(offShelfRecord: record)) {
                    BookCoverImage(coverURL: record.coverUrl, title: record.title, author: record.author)
                }
            }
            .accessibilityHint(localized("搜索"))
        }
    }

    /// Runs a search as the keyboard's own search key does: the field keeps the words
    /// and stays active, the keyboard goes.
    private func searchAgain(_ text: String) {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil, from: nil, for: nil
        )
        onSearch(text)
    }
}

/// A section's head: the title in bold serif, 清除 on the same baseline at the trailing
/// end, and a rule under both that spans the column, where a row's starts at its text.
private struct SearchRecentsHeader: View {
    let title: String
    /// 清除 alone does not say which list it empties.
    let clearAccessibilityLabel: String
    let onClear: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DSSpacing.md) {
            Text(title)
                .font(DSFont.serifSectionTitle)
                .foregroundStyle(DSColor.textPrimary)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // Borderless, so only the word answers a tap and not the whole row.
            Button(localized("清除"), action: onClear)
                .buttonStyle(.borderless)
                .font(DSFont.body)
                .foregroundStyle(DSColor.textPrimary)
                .contentShape(Rectangle().inset(by: -DSSpacing.sm))
                .accessibilityLabel(clearAccessibilityLabel)
        }
        .padding(.top, DSSpacing.xl)
        .padding(.bottom, DSSpacing.sm)
        .alignmentGuide(.listRowSeparatorLeading) { _ in 0 }
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
    }
}

/// A past search: a magnifying glass, then the words.
private struct RecentQueryLabel: View {
    let query: String

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            // A size under the words, as Apple Books draws it.
            Image(systemName: "magnifyingglass")
                .font(DSFont.subheadline)
                .foregroundStyle(DSColor.textSecondary)
                .accessibilityHidden(true)
            Text(query)
                .font(DSFont.body)
                .foregroundStyle(DSColor.textPrimary)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .alignmentGuide(.listRowSeparatorLeading) { $0[.leading] }
        }
        .padding(.leading, DSSpacing.sm)
        .padding(.vertical, DSSpacing.md)
        .alignmentGuide(.listRowSeparatorTrailing) { $0[.trailing] }
        .contentShape(Rectangle())
    }
}

private extension View {
    /// A row of the recents lists: the search list's inset, and the page behind it.
    func searchRecentsRow() -> some View {
        listRowInsets(EdgeInsets(
            top: 0,
            leading: DSLayout.searchListHorizontalInset,
            bottom: 0,
            trailing: DSLayout.searchListHorizontalInset
        ))
        .listRowBackground(Color.clear)
    }
}

#Preview("最近搜索與最近閱讀") {
    SearchRecentsList(
        queries: ["紅樓夢", "三體"],
        books: [],
        onSearch: { _ in },
        onRemoveQuery: { _ in },
        onHideQuery: { _ in },
        onClearQueries: {},
        onOpenBook: { _ in },
        onRemoveBook: { _ in },
        onHideBook: { _ in },
        onClearBooks: {}
    )
}
