import Foundation

/// Books read that are no longer on the shelf, kept the way legado keeps its 閱讀記錄,
/// which outlives the book: an online book read or listened to without being added — a
/// book read stays off the shelf, an audiobook goes once its player closes — and a book
/// removed from the shelf after it was read. Only the name, author and cover stay behind.
/// 搜索's 最近閱讀 lists them beside the shelf's books and searches for one by name again,
/// as legado opens a record whose book is gone.
///
/// Kept on this device in user defaults, where `@AppStorage(OffShelfReadRecords.storageKey)`
/// reads it.
struct OffShelfReadRecords: Equatable {
    struct Record: Codable, Equatable, Sendable {
        let title: String
        let author: String
        let coverUrl: String
        let lastRead: Date
        var sourceKey: String?
        var sourceGroup: String?

        init(
            title: String,
            author: String,
            coverUrl: String,
            lastRead: Date,
            sourceKey: String? = nil,
            sourceGroup: String? = nil
        ) {
            self.title = title
            self.author = author
            self.coverUrl = coverUrl
            self.lastRead = lastRead
            self.sourceKey = sourceKey
            self.sourceGroup = sourceGroup
        }
    }

    static let storageKey = "yd_off_shelf_read_records"
    /// How many it keeps, newest first.
    static let limit = 10

    private(set) var records: [Record]

    init(records: [Record] = []) {
        self.records = Array(records.prefix(Self.limit))
    }

    func recording(_ record: Record) -> OffShelfReadRecords {
        recording([record])
    }

    func removing(title: String, author: String) -> OffShelfReadRecords {
        let target = Self.bookKey(title: title, author: author)
        let filtered = records.filter { Self.bookKey(title: $0.title, author: $0.author) != target }
        return OffShelfReadRecords(records: filtered)
    }

    private func recording(_ additions: [Record]) -> OffShelfReadRecords {
        // 书架顺序不是阅读顺序，先和已有记录按时间合并，再按作品去重并截断。
        var seen = Set<String>()
        var latest: [Record] = []
        for item in (additions + records).sorted(by: { $0.lastRead > $1.lastRead }) {
            guard seen.insert(Self.bookKey(title: item.title, author: item.author)).inserted else { continue }
            latest.append(item)
            if latest.count == Self.limit { break }
        }
        return OffShelfReadRecords(records: latest)
    }

    /// One book, whatever its title's width and spacing — the key search results merge by.
    static func bookKey(title: String, author: String) -> String {
        SearchBook.makeKey(name: title, author: author)
    }

    /// Notes a book read, or being read, that is not on the shelf.
    static func record(
        title: String,
        author: String,
        coverUrl: String,
        sourceKey: String? = nil,
        sourceGroup: String? = nil,
        at date: Date = Date(),
        defaults: UserDefaults = .standard
    ) {
        record(
            [Record(
                title: title,
                author: author,
                coverUrl: coverUrl,
                lastRead: date,
                sourceKey: sourceKey,
                sourceGroup: sourceGroup
            )],
            defaults: defaults
        )
    }

    /// 按隐私策略统一判断是否记录未入书架的阅读/收听/观看记录，避免详情页重复判断。
    @MainActor
    static func recordIfAllowed(
        title: String,
        author: String,
        coverUrl: String,
        sourceURL: String?,
        sourceGroup: String?,
        at date: Date = Date(),
        privacy: PrivacySettingsStore = .shared,
        defaults: UserDefaults = .standard
    ) {
        guard privacy.shouldRecordReadingHistory(
            sourceURL: sourceURL,
            sourceGroup: sourceGroup,
            title: title,
            author: author
        ) else { return }
        record(
            title: title,
            author: author,
            coverUrl: coverUrl,
            sourceKey: sourceURL,
            sourceGroup: sourceGroup,
            at: date,
            defaults: defaults
        )
    }

    static func remove(title: String, author: String, defaults: UserDefaults = .standard) {
        guard let stored = defaults.string(forKey: storageKey).flatMap(OffShelfReadRecords.init(rawValue:)) else { return }
        let updated = stored.removing(title: title, author: author)
        if updated != stored { defaults.set(updated.rawValue, forKey: storageKey) }
    }

    static func clear(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: storageKey)
    }

    static func record(_ entries: [Record], defaults: UserDefaults) {
        let additions = entries.compactMap { item -> Record? in
            let title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return nil }
            return Record(
                title: title,
                author: item.author,
                coverUrl: item.coverUrl,
                lastRead: item.lastRead,
                sourceKey: item.sourceKey,
                sourceGroup: item.sourceGroup
            )
        }
        guard !additions.isEmpty else { return }
        let stored = defaults.string(forKey: storageKey).flatMap(OffShelfReadRecords.init(rawValue:))
            ?? OffShelfReadRecords()
        let updated = stored.recording(additions)
        if updated != stored { defaults.set(updated.rawValue, forKey: storageKey) }
    }
}

extension OffShelfReadRecords: RawRepresentable {
    /// A stored list that does not read back as one is logged and starts the list over.
    init?(rawValue: String) {
        do {
            let records = try JSONDecoder().decode([Record].self, from: Data(rawValue.utf8))
            self.init(records: records)
        } catch {
            AppLogger.error("Off-shelf read records: stored list is unreadable, starting over", error: error)
            return nil
        }
    }

    var rawValue: String {
        do {
            return String(decoding: try JSONEncoder().encode(records), as: UTF8.self)
        } catch {
            AppLogger.error("Off-shelf read records: list could not be stored", error: error)
            return "[]"
        }
    }
}
