import CryptoKit
import Foundation

/// 下载和阅读共用同一个来源快照。登录变化后，已发出的请求不能给新会话提供图片。
struct OnlineImageScope: Equatable, Sendable {
    let sourceID: UUID?
    let sourceKey: String?
    let loginPartition: String?
    let revision: UInt64?
    private(set) var decodeRule = ""
    private var rate = ""
    private var cookieJarEnabled = false

    init(sourceID: UUID? = nil, sourceKey: String? = nil) {
        self.sourceID = sourceID
        self.sourceKey = sourceKey
        let state = sourceKey.map { LoginManager.shared.imageLoginState(sourceUrl: $0) }
        loginPartition = state?.partition
        revision = state?.revision
    }

    init(source: BookSource) {
        self.init(sourceID: source.id, sourceKey: source.bookSourceUrl)
        decodeRule = source.ruleContent.imageDecode
        rate = source.concurrentRate
        cookieJarEnabled = source.enabledCookieJar
    }

    func inheritedHeaders(_ headers: [String: String], for src: String) -> [String: String] {
        guard let sourceKey else { return headers }
        let base = URL(string: BookSource.cleanedURL(sourceKey))
        let target = URL(string: src)
        let allowed = SourceRequestHeaderScope(urls: [base].compactMap { $0 })
        var inherited = allowed.inheritedHeaders(headers, for: target)
        // CDN 需要防盗链来源时只传站点根地址，不传源路径、查询参数或登录信息。
        if !allowed.contains(target), let base, let target,
           SourceRequestHeaderScope.origin(base) != nil,
           target.scheme == "https" || (target.scheme == "http" && base.scheme == "http"),
           headers.keys.contains(where: { $0.lowercased() == "referer" }),
           var origin = URLComponents(url: base, resolvingAgainstBaseURL: false) {
            origin.user = nil
            origin.password = nil
            origin.path = "/"
            origin.query = nil
            origin.fragment = nil
            inherited["Referer"] = origin.string
        }
        return inherited
    }

    func data(for request: URLRequest, session: URLSession) async throws -> (Data, URLResponse) {
        guard let url = request.url else { throw URLError(.badURL) }
        guard isCurrent else { throw CancellationError() }
        // 图片自己的显式请求选项仅属于第一次请求的目标域，跳转复用源请求的过滤规则。
        let executor = SourceRequestExecutor(session: session, rate: rate, rateKey: sourceKey ?? "",
            cookieJarEnabled: cookieJarEnabled, cookieScope: SourceRequestHeaderScope(urls: [url]),
            requestValidator: { _ in guard isCurrent else { throw CancellationError() } })
        let result = try await executor.data(for: request)
        guard isCurrent else { throw CancellationError() }
        return result
    }

    var isCurrent: Bool {
        guard let sourceKey else { return true }
        let current = LoginManager.shared.imageLoginState(sourceUrl: sourceKey)
        return revision == current.revision && loginPartition == current.partition
    }

    static func headers(_ layers: [String: String]...) -> [String: String] {
        var result = [String: String]()
        for layer in layers {
            for name in layer.keys.sorted() { result[name.lowercased()] = layer[name] }
        }
        return result
    }
}

/// 仍按书分目录，旧版只按 URL 命名的图片保留在原处，不能推断它属于哪个会话。
struct OnlineImageDiskCache {
    let directory: URL
    private let fileManager: FileManager

    init(directory: URL, fileManager: FileManager = .default) {
        self.directory = directory
        self.fileManager = fileManager
    }

    /// Extensions worth preserving from the URL. Anything else (a query-string URL, an API
    /// endpoint) is stored as `.img`; the decoder sniffs the bytes, it never reads the name.
    private static let knownExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "bmp", "heic", "heif", "avif", "svg"
    ]

    static func filename(for url: String, headers: [String: String] = [:],
                         scope: OnlineImageScope = .init()) -> String {
        // 长度前缀保证来源、URL、请求头的分界不受输入内容影响。
        var hash = SHA256()
        func add(_ value: String) {
            hash.update(data: Data("\(value.utf8.count):".utf8))
            hash.update(data: Data(value.utf8))
        }
        add(scope.sourceID?.uuidString ?? "")
        add(scope.sourceKey ?? "")
        add(scope.loginPartition ?? "")
        add(scope.decodeRule)
        add(url)
        add(URL(string: url).map { CookieStore.shared.requestHeader(for: $0) } ?? "")
        let normalized = OnlineImageScope.headers(headers)
        for name in normalized.keys.sorted() {
            add(name)
            add(normalized[name] ?? "")
        }
        let hex = hash.finalize().map { String(format: "%02x", $0) }.joined()
        let ext = (URL(string: url)?.pathExtension ?? "").lowercased()
        return "v2-\(hex)." + (knownExtensions.contains(ext) ? ext : "img")
    }

    func fileURL(for url: String, headers: [String: String] = [:], scope: OnlineImageScope = .init()) -> URL {
        directory.appendingPathComponent(Self.filename(for: url, headers: headers, scope: scope))
    }

    func contains(_ url: String, headers: [String: String] = [:], scope: OnlineImageScope = .init()) -> Bool {
        fileManager.fileExists(atPath: fileURL(for: url, headers: headers, scope: scope).path)
    }

    func read(_ file: URL) -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        catch {
            AppLogger.cache("[Offline] 读取缓存插图失败", level: .error)
            return nil
        }
    }

    /// 只为旧离线记录补下载，不把普通在线阅读变成整书离线下载。
    struct Refill: Sendable {
        let legacy: URL
        let target: URL
        let source: String
        let headers: [String: String]
        let scope: OnlineImageScope

        func publish(_ data: Data) {
            guard scope.isCurrent,
                  target.lastPathComponent == OnlineImageDiskCache.filename(for: source, headers: headers, scope: scope),
                  FileManager.default.fileExists(atPath: legacy.path) else { return }
            do {
                // 不重建下载期间被用户删除的书籍目录。
                try data.write(to: target, options: .atomic)
                CacheAutoCleaner.shared.noteWrite(bytes: data.count)
            } catch {
                AppLogger.cache("[Offline] 旧插图补下载落盘失败", level: .error)
            }
        }
    }

    func refill(for source: String, target: URL, headers: [String: String], scope: OnlineImageScope) -> Refill? {
        let hex = SHA256.hash(data: Data(source.utf8)).map { String(format: "%02x", $0) }.joined()
        let legacy = directory.appendingPathComponent(hex + "." + target.pathExtension)
        guard fileManager.fileExists(atPath: legacy.path) else { return nil }
        return Refill(legacy: legacy, target: target, source: source, headers: headers, scope: scope)
    }

    func write(_ data: Data, to file: URL) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        CacheAutoCleaner.shared.noteWrite(bytes: data.count)
    }
}
