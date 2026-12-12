import Foundation
import Darwin
import Network

/// 仅配置导入：不执行源脚本、不抓取文章、不打开登录页面。
/// 文件、URL、Share/Open-In共用同一展开、比较与报告路径。
enum RSSImportService {
    enum Input: Sendable {
        case data(Data)
        case file(URL)
        case remote(URL)
        case prepared(Loaded)
    }

    struct Limits: Sendable {
        var bytesPerDocument = 8 * 1024 * 1024
        var totalBytes = 24 * 1024 * 1024
        var documents = 32
        var depth = 4
        var entries = 2000
    }

    enum Issue: String, Error, Sendable {
        case invalidFormat, invalidURL, network, responseTooLarge, documentLimit, depthLimit, entryLimit, repeatedURL
        case stalePlan, persistence
        var message: String {
            switch self {
            case .invalidFormat: localized("訂閱配置格式或欄位類型不正確")
            case .invalidURL: localized("訂閱包網址必須是無帳密的 HTTP 或 HTTPS 網址")
            case .network: localized("訂閱包下載失敗，未執行源腳本")
            case .responseTooLarge: localized("訂閱包超過大小限制")
            case .documentLimit: localized("訂閱包超過請求數量限制")
            case .depthLimit: localized("訂閱包超過展開層級限制")
            case .entryLimit: localized("訂閱包超過項目數量限制")
            case .repeatedURL: localized("重複或循環的訂閱包網址已停止展開")
            case .stalePlan: localized("本地訂閱已變更，請重新比較後再匯入")
            case .persistence: localized("訂閱儲存失敗，請重試；尚未回報儲存成功")
            }
        }
    }

    struct Candidate: Identifiable, Sendable {
        let id = UUID()
        var source: RSSSource?
        var issue: Issue?
        var location: String
        var correctedFields: Int = 0
    }

    struct Loaded: Sendable {
        var candidates: [Candidate]
        var requests: Int
        var bytes: Int
    }

    enum Disposition: String, Sendable {
        case add, update, unchanged, duplicate, invalid
        var selectable: Bool { self == .add || self == .update }
        var label: String {
            switch self {
            case .add: localized("新增")
            case .update: localized("更新")
            case .unchanged: localized("不變，跳過")
            case .duplicate: localized("重複，跳過")
            case .invalid: localized("無法匯入")
            }
        }
    }

    struct Row: Identifiable, Sendable {
        var id: UUID
        var source: RSSSource?
        var disposition: Disposition
        var issue: Issue?
        var location: String
        var changedFields: Int = 0
        var unknownFields: Int = 0
        var correctedFields: Int = 0
    }

    struct Snapshot: Sendable {
        var revision: UInt64
        var sources: [RSSSource]
        var folders: [RSSFolder]

        /// OPML 和手工新增都跳过已有地址，并从每组原来的最大序号接着排。
        func adding(_ incoming: [RSSSource]) -> Changes {
            var changes = Changes(revision: revision, sources: sources, folders: folders,
                                  changedIDs: [], added: 0, updated: 0, skipped: 0, errors: 0)
            var keys = Set<String>()
            var orders: [String: Int] = [:]
            var names = Set(folders.map { $0.name.folding(options: .caseInsensitive, locale: nil) })
            var nextFolder = (folders.lazy.map(\.sortOrder).max() ?? -1) + 1
            for source in sources {
                keys.insert(source.sourceKey)
                let group = source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                orders[group] = max(orders[group] ?? source.sortOrder, source.sortOrder)
            }
            for var source in incoming {
                guard keys.insert(source.sourceKey).inserted else { changes.skipped += 1; continue }
                let group = source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                source.sourceGroup = group.isEmpty ? nil : group
                if !group.isEmpty, names.insert(group.folding(options: .caseInsensitive, locale: nil)).inserted {
                    changes.folders.append(RSSFolder(name: group, sortOrder: nextFolder))
                    nextFolder += 1
                }
                source.sortOrder = (orders[group] ?? -1) + 1
                orders[group] = source.sortOrder
                changes.sources.append(source)
                changes.changedIDs.insert(source.id)
                changes.added += 1
            }
            return changes
        }
    }

    struct Plan: Sendable {
        var snapshot: Snapshot
        var rows: [Row]
        var initialSelection: Set<UUID>
        var additions: Int
        var updates: Int
        var skips: Int
        var errors: Int
    }

    struct Changes: Sendable {
        var revision: UInt64
        var sources: [RSSSource]
        var folders: [RSSFolder]
        var changedIDs: Set<String>
        var added: Int
        var updated: Int
        var skipped: Int
        var errors: Int
    }

    typealias Fetch = @Sendable (URL, Int) async throws -> Data

    nonisolated static func load(_ input: Input, limits: Limits = .init(), fetch: Fetch? = nil) async throws -> Loaded {
        let onMain = { Thread.isMainThread }()
        let started = SourcePerfTrace.now
        var loader = Loader(limits: limits, fetch: fetch)
        defer {
            SourcePerfTrace.record("rss.import.load",
                "main=\(onMain) entries=\(loader.candidates.count) bytes=\(loader.bytes) requests=\(loader.visited.count)",
                since: started, thresholdMs: 1, mainThreadStallBreadcrumb: false)
        }
        switch input {
        case .data(let data): try await loader.expand(data, depth: 0, location: "1")
        case .file(let url):
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let size = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard size.isRegularFile == true, let bytes = size.fileSize, bytes <= limits.bytesPerDocument else {
                throw Issue.responseTooLarge
            }
            let data: Data
            do {
                data = try DocumentImportReader.read(url, maximumBytes: limits.bytesPerDocument)
            } catch DocumentImportReader.Failure.tooLarge {
                throw Issue.responseTooLarge
            }
            try await loader.expand(data, depth: 0, location: "1")
        case .remote(let url): try await loader.remote(url.absoluteString, depth: 0, location: "1")
        case .prepared(let loaded): return loaded
        }
        try Task.checkCancellation()
        return Loaded(candidates: loader.candidates, requests: loader.visited.count, bytes: loader.bytes)
    }

    nonisolated static func compare(_ loaded: Loaded, with snapshot: Snapshot) async throws -> Plan {
        try Task.checkCancellation()
        return try SourcePerfTrace.span("rss.import.compare", "main=\(Thread.isMainThread) sources=\(snapshot.sources.count) entries=\(loaded.candidates.count)") {
            let existing = Dictionary(grouping: snapshot.sources, by: \.sourceKey)
            let ids = Dictionary(grouping: snapshot.sources, by: \.id)
            var seen = Set<String>()
            let rows = try loaded.candidates.map { candidate -> Row in
                var row = Row(id: candidate.id, source: candidate.source, disposition: .invalid,
                              issue: candidate.issue, location: candidate.location, correctedFields: candidate.correctedFields)
                guard var source = candidate.source else { return row }
                row.unknownFields = try LegadoSourceJSONParser.unknownFieldCount(in: source)
                guard seen.insert(source.sourceKey).inserted else { row.disposition = .duplicate; return row }
                guard let matches = existing[source.sourceKey] else { row.disposition = .add; return row }
                guard matches.count == 1, let old = matches.first, ids[old.id]?.count == 1 else {
                    row.issue = .invalidFormat
                    return row
                }
                // 源规则更新，本地组织和用户设置不被外包重置。
                source.id = old.id
                source.name = old.name
                source.sourceGroup = old.sourceGroup
                source.enabled = old.enabled
                source.sortOrder = old.sortOrder
                source.customOrder = old.customOrder
                source.newArticleNotificationsEnabled = old.newArticleNotificationsEnabled
                source.articleSortOrder = old.articleSortOrder
                source.homepageURL = old.homepageURL
                source.customRule = old.customRule
                source.resolvedFeedURL = old.resolvedFeedURL
                source.faviconURL = source.sourceIcon ?? old.faviconURL
                let before = try LegadoSourceJSONParser.exportJSON(from: old)
                let after = try LegadoSourceJSONParser.exportJSON(from: source)
                row.changedFields = Set(before.keys).union(after.keys).filter { key in
                    let a = before[key].map { ["v": $0] } ?? [:]
                    let b = after[key].map { ["v": $0] } ?? [:]
                    return !NSDictionary(dictionary: a).isEqual(to: b)
                }.count
                row.source = source
                row.disposition = row.changedFields == 0 ? .unchanged : .update
                return row
            }
            return Plan(snapshot: snapshot, rows: rows,
                        initialSelection: Set(rows.filter { $0.disposition.selectable }.map(\.id)),
                        additions: rows.filter { $0.disposition == .add }.count,
                        updates: rows.filter { $0.disposition == .update }.count,
                        skips: rows.filter { $0.disposition == .unchanged || $0.disposition == .duplicate }.count,
                        errors: rows.filter { $0.disposition == .invalid }.count)
        }
    }

    nonisolated static func changes(for plan: Plan, selected: Set<UUID>) async throws -> Changes {
        try Task.checkCancellation()
        return SourcePerfTrace.span("rss.import.merge", "main=\(Thread.isMainThread) entries=\(plan.rows.count)") {
            var result = Changes(revision: plan.snapshot.revision, sources: plan.snapshot.sources,
                                 folders: plan.snapshot.folders, changedIDs: [], added: 0, updated: 0, skipped: 0, errors: 0)
            let positions = result.sources.enumerated().reduce(into: [String: Int]()) { $0[$1.element.id] = $1.offset }
            var groupNames = Set(result.folders.map { $0.name.lowercased() })
            var nextOrder = (result.sources.map(\.sortOrder).max() ?? -1) + 1
            var nextFolderOrder = (result.folders.map(\.sortOrder).max() ?? -1) + 1
            for row in plan.rows {
                guard selected.contains(row.id), row.disposition.selectable, var source = row.source else {
                    if row.disposition == .invalid { result.errors += 1 } else { result.skipped += 1 }
                    continue
                }
                if row.disposition == .update, let index = positions[source.id] {
                    result.sources[index] = source
                    result.updated += 1
                } else {
                    source.sortOrder = nextOrder
                    nextOrder += 1
                    result.sources.append(source)
                    result.added += 1
                    if let group = source.sourceGroup?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !group.isEmpty, groupNames.insert(group.lowercased()).inserted {
                        result.folders.append(RSSFolder(name: group, sortOrder: nextFolderOrder))
                        nextFolderOrder += 1
                    }
                }
                result.changedIDs.insert(source.id)
            }
            return result
        }
    }

    /// 导入包不继承Cookie或认证；复用分块响应收集与现有重定向合同。
    nonisolated static func download(_ url: URL, maximumBytes: Int, withoutUserAgent: Bool = false) async throws -> Data {
        try await download(url, maximumBytes: maximumBytes, nested: false, withoutUserAgent: withoutUserAgent)
    }

    nonisolated private static func download(_ url: URL, maximumBytes: Int, nested: Bool, withoutUserAgent: Bool = false) async throws -> Data {
        guard validURL(url, nested: nested) else { throw Issue.invalidURL }
        if nested { try await requirePublicAddress(url) }
        guard maximumBytes > 0 else { throw Issue.responseTooLarge }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 20
        configuration.timeoutIntervalForResource = 40
        let session = URLSession.trusting(configuration)
        defer { session.invalidateAndCancel() }
        let policy = ImportRedirectPolicy(nested: nested)
        var request = URLRequest(url: url)
        if withoutUserAgent {
            // Android RuleUpdate 的 #requestWithoutUA 合同：片段仅是配置标记，UA为字符串null。
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { throw Issue.invalidURL }
            components.fragment = nil
            guard let address = components.url else { throw Issue.invalidURL }
            request.url = address; request.setValue("null", forHTTPHeaderField: "User-Agent")
        }
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data: Data, response: URLResponse
        do {
            (data, response) = try await BoundedResponseLoader.load(request, session: session, limit: maximumBytes,
                transport: "sourceImport", taskDelegate: policy)
        } catch FetchError.responseTooLarge { throw Issue.responseTooLarge }
        if let failure = policy.failure { throw failure }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else { throw Issue.network }
        return data
    }

    static func validURL(_ url: URL, nested: Bool = false) -> Bool {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? ""), let host = url.host?.lowercased(),
              !host.isEmpty, url.user == nil, url.password == nil else { return false }
        guard nested else { return true }
        guard host != "localhost", !host.hasSuffix(".localhost"), !host.hasSuffix(".local"),
              !host.hasSuffix(".lan"), !host.hasSuffix(".internal") else { return false }
        return publicLiteral(host)
    }

    private static func publicLiteral(_ host: String) -> Bool {
        let plain = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")).split(separator: "%", maxSplits: 1).first.map(String.init) ?? host
        if let address = IPv4Address(plain) {
            let bytes = Array(address.rawValue)
            return bytes[0] != 0 && bytes[0] != 10 && bytes[0] != 127 && bytes[0] < 224
                && !(bytes[0] == 169 && bytes[1] == 254)
                && !(bytes[0] == 172 && (16...31).contains(bytes[1]))
                && !(bytes[0] == 192 && bytes[1] == 168)
                && !(bytes[0] == 100 && (64...127).contains(bytes[1]))
        }
        if let address = IPv6Address(plain) {
            let bytes = Array(address.rawValue)
            if bytes.prefix(10).allSatisfy({ $0 == 0 }), bytes[10] == 255, bytes[11] == 255,
               let mapped = IPv4Address(Data(bytes.suffix(4))) { return publicLiteral(mapped.debugDescription) }
            return !bytes.allSatisfy({ $0 == 0 }) && !(bytes.dropLast().allSatisfy({ $0 == 0 }) && bytes.last == 1)
                && bytes[0] & 0xfe != 0xfc && !(bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80) && bytes[0] != 0xff
        }
        return true
    }

    /// 包内地址和其重定向在发请求前解析DNS；拒绝任何私网解析结果。DNS等待不放主线程。
    @concurrent fileprivate static func requirePublicAddress(_ url: URL) async throws {
        try Task.checkCancellation()
        guard validURL(url, nested: true), let host = url.host else { throw Issue.invalidURL }
        try SourcePerfTrace.span("rss.import.dns", "main=\\(Thread.isMainThread)") {
            var addresses: UnsafeMutablePointer<addrinfo>?
            let hostname = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            guard getaddrinfo(hostname, nil, nil, &addresses) == 0, let first = addresses else { throw Issue.network }
            defer { freeaddrinfo(first) }
            var cursor: UnsafeMutablePointer<addrinfo>? = first
            var count = 0
            while let entry = cursor {
                count += 1
                guard count <= 64, let address = entry.pointee.ai_addr else { throw Issue.invalidURL }
                var numeric = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                guard getnameinfo(address, entry.pointee.ai_addrlen, &numeric, socklen_t(numeric.count), nil, 0, NI_NUMERICHOST) == 0,
                      publicLiteral(String(cString: numeric)) else { throw Issue.invalidURL }
                cursor = entry.pointee.ai_next
            }
        }
        try Task.checkCancellation()
    }

    private struct Loader {
        let limits: Limits
        let fetch: Fetch?
        var candidates: [Candidate] = []
        var visited: Set<String> = []
        var bytes = 0
        var limited = false

        mutating func issue(_ issue: Issue, _ location: String) {
            candidates.append(Candidate(issue: issue, location: location))
        }

        mutating func remote(_ raw: String, depth: Int, location: String) async throws {
            guard !limited else { return }
            guard depth <= limits.depth else { issue(.depthLimit, location); return }
            guard let url = URL(string: raw), RSSImportService.validURL(url, nested: depth > 0) else { issue(.invalidURL, location); return }
            var key = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            key.fragment = nil // 包下载去环；绝不用于源sourceKey。
            let identity = key.url!.absoluteString
            guard !visited.contains(identity) else { issue(.repeatedURL, location); return }
            guard visited.count < limits.documents else { issue(.documentLimit, location); limited = true; return }
            visited.insert(identity)
            do {
                try Task.checkCancellation()
                let maximumBytes = min(limits.bytesPerDocument, max(0, limits.totalBytes - bytes))
                let data: Data
                if let fetch { data = try await fetch(url, maximumBytes) }
                else { data = try await RSSImportService.download(url, maximumBytes: maximumBytes, nested: depth > 0) }
                try Task.checkCancellation()
                try await expand(data, depth: depth, location: location)
            } catch is CancellationError { throw CancellationError() }
            catch {
                if Task.isCancelled { throw CancellationError() }
                issue((error as? Issue) ?? .network, location)
            }
        }

        mutating func expand(_ data: Data, depth: Int, location: String) async throws {
            try Task.checkCancellation()
            guard !limited else { return }
            guard data.count <= limits.bytesPerDocument, data.count <= limits.totalBytes - bytes else {
                issue(.responseTooLarge, location); limited = true; return
            }
            bytes += data.count
            let raw: Any
            do {
                raw = try SourcePerfTrace.span("rss.import.decode", "main=\(Thread.isMainThread) bytes=\(data.count)") {
                    try JSONSerialization.jsonObject(with: data)
                }
            } catch { issue(.invalidFormat, location); return }
            if let wrapper = raw as? [String: Any], let urls = wrapper["sourceUrls"] {
                guard let entries = urls as? [Any] else { issue(.invalidFormat, location); return }
                for (index, entry) in entries.enumerated() {
                    guard !limited else { break }
                    guard candidates.count < limits.entries else { issue(.entryLimit, location); limited = true; break }
                    guard let value = entry as? String else { issue(.invalidURL, "\(location).\(index + 1)"); continue }
                    try await remote(value, depth: depth + 1, location: "\(location).\(index + 1)")
                }
                return
            }
            let entries: [Any]
            if let array = raw as? [Any] { entries = array }
            else if let object = raw as? [String: Any] { entries = [object] }
            else { issue(.invalidFormat, location); return }
            for (index, entry) in entries.enumerated() {
                try Task.checkCancellation()
                guard candidates.count < limits.entries else { issue(.entryLimit, location); limited = true; break }
                let path = "\(location).\(index + 1)"
                guard let object = entry as? [String: Any] else { issue(.invalidFormat, path); continue }
                do {
                    let parsed = try LegadoSourceJSONParser.parseSourceWithReport(from: object)
                    candidates.append(Candidate(source: parsed.source, location: path, correctedFields: parsed.correctedFields))
                }
                catch { issue(.invalidFormat, path) }
            }
        }
    }
}

private final class ImportRedirectPolicy: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var redirects = 0
    private var storedFailure: RSSImportService.Issue?
    private let nested: Bool
    var failure: RSSImportService.Issue? { lock.withLock { storedFailure } }
    init(nested: Bool) { self.nested = nested }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        let allowed = lock.withLock { redirects += 1; return redirects <= 4 }
        guard allowed, let url = request.url, RSSImportService.validURL(url, nested: nested),
              !(response.url?.scheme == "https" && url.scheme == "http") else {
            lock.withLock { storedFailure = .invalidURL }
            completionHandler(nil)
            return
        }
        guard nested else { completionHandler(request); return }
        Task {
            do { try await RSSImportService.requirePublicAddress(url); completionHandler(request) }
            catch {
                lock.withLock { storedFailure = (error as? RSSImportService.Issue) ?? .network }
                completionHandler(nil)
            }
        }
    }
}
