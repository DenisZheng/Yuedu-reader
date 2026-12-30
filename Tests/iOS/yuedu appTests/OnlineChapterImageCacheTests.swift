@testable import YueduCoreText
import Foundation
import CryptoKit
import Testing
import UIKit
@testable import yuedu_app

/// Offline download of a PROSE chapter's illustrations, and the reader reading them back.
///
/// Before this, only comics downloaded their images: a "downloaded" light novel still needed a
/// live connection to show its 插图 pages, and every re-open re-fetched every plate. Legado has
/// always cached chapter images per book (`BookHelp.saveImage` → `ImageProvider`).
@Suite("Offline chapter illustrations", .serialized)
@MainActor
struct OnlineChapterImageCacheTests {

    private static func pngData(pixels size: CGSize) -> Data {
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).pngData { ctx in
            UIColor.systemOrange.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
        }
    }

    private static func temporaryRoots() -> (roots: OfflineStorageRoots, cleanup: () -> Void) {
        let base = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("yd-offline-\(UUID().uuidString)", isDirectory: true)
        let roots = OfflineStorageRoots(
            textRoot: base.appendingPathComponent("text", isDirectory: true),
            mangaRoot: base.appendingPathComponent("manga", isDirectory: true)
        )
        return (roots, { try? FileManager.default.removeItem(at: base) })
    }

    private static func renderSettings() -> ReaderRenderSettings {
        ReaderRenderSettings(
            theme: "test",
            textColor: .label,
            backgroundColor: .systemBackground,
            fontSize: 18,
            lineHeightMultiple: 1.4,
            lineSpacing: 0,
            paragraphSpacing: 8,
            letterSpacing: 0,
            marginH: 16,
            marginV: 16,
            footerHeight: 0,
            contentInsets: .zero,
            writingMode: .horizontal
        )
    }

    // MARK: - Disk cache naming

    @Test("a URL maps to one stable filename, keeping a usable extension")
    func filenameIsStableAndKeepsExtension() {
        let url = "https://picture.302258.xyz/1/1614/54785/67547.jpg"
        let first = OnlineImageDiskCache.filename(for: url)
        #expect(first == OnlineImageDiskCache.filename(for: url))
        #expect(first.hasSuffix(".jpg"))
        #expect(first != OnlineImageDiskCache.filename(for: url + "?v=2"))
        // An endpoint-shaped URL has no extension to keep.
        #expect(OnlineImageDiskCache.filename(for: "https://a.example/img?id=7").hasSuffix(".img"))
    }

    // MARK: - Download

    @Test("illustrations are downloaded with the source's headers, failures skipped")
    func downloadsWhatItCanAndSkipsTheRest() async {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let bookId = UUID()
        let downloader = StubOfflineImageDownloader(
            payload: Self.pngData(pixels: CGSize(width: 40, height: 30)),
            failingURLs: ["https://plates.example/dead.jpg"]
        )
        let store = OfflineChapterStore(roots: roots, imageDownloader: downloader)

        let stored = await store.persistTextImages(
            OfflineTextImageRequest(
                bookId: bookId,
                images: [
                    OfflineMangaImageRequest(
                        sourceURL: "https://plates.example/1.jpg",
                        headers: ["User-Agent": "source-ua"]
                    ),
                    OfflineMangaImageRequest(
                        sourceURL: "https://plates.example/dead.jpg",
                        headers: ["User-Agent": "source-ua"]
                    ),
                    OfflineMangaImageRequest(
                        sourceURL: "https://plates.example/2.jpg",
                        headers: ["User-Agent": "source-ua"]
                    ),
                ]
            )
        )

        #expect(stored == 2)
        let cache = OnlineImageDiskCache(directory: roots.textImagesDirectory(bookId: bookId))
        #expect(cache.contains("https://plates.example/1.jpg", headers: ["User-Agent": "source-ua"]))
        #expect(cache.contains("https://plates.example/2.jpg", headers: ["User-Agent": "source-ua"]))
        // The dead plate must not leave a placeholder behind — a chapter with one missing
        // illustration is still a downloaded chapter.
        #expect(!cache.contains("https://plates.example/dead.jpg", headers: ["User-Agent": "source-ua"]))
        #expect(await downloader.userAgents.allSatisfy { $0 == "source-ua" })
    }

    @Test("a second run does not re-download what is already on disk")
    func alreadyCachedImagesAreSkipped() async {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let bookId = UUID()
        let downloader = StubOfflineImageDownloader(
            payload: Self.pngData(pixels: CGSize(width: 40, height: 30))
        )
        let store = OfflineChapterStore(roots: roots, imageDownloader: downloader)
        let request = OfflineTextImageRequest(
            bookId: bookId,
            images: [OfflineMangaImageRequest(sourceURL: "https://plates.example/1.jpg", headers: [:])]
        )

        #expect(await store.persistTextImages(request) == 1)
        let afterFirst = await downloader.requestCount
        #expect(await store.persistTextImages(request) == 0)
        #expect(await downloader.requestCount == afterFirst)
    }

    @Test("downloaded illustrations survive removeBook only until the book goes")
    func removeBookDropsTheImages() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let bookId = UUID()
        let store = OfflineChapterStore(
            roots: roots,
            imageDownloader: StubOfflineImageDownloader(
                payload: Self.pngData(pixels: CGSize(width: 40, height: 30))
            )
        )
        _ = await store.persistTextImages(
            OfflineTextImageRequest(
                bookId: bookId,
                images: [OfflineMangaImageRequest(sourceURL: "https://plates.example/1.jpg", headers: [:])]
            )
        )
        #expect(await store.storageByteCount(bookId: bookId) > 0)

        try await store.removeBook(bookId: bookId)
        #expect(await store.storageByteCount(bookId: bookId) == 0)
    }

    // MARK: - Read back

    @Test("the reader draws a downloaded illustration without touching the network")
    func readerPrefersTheDownloadedCopy() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let bookId = UUID()
        let src = "https://plates.example/\(UUID().uuidString).png"
        let cache = OnlineImageDiskCache(directory: roots.textImagesDirectory(bookId: bookId))
        try cache.write(Self.pngData(pixels: CGSize(width: 60, height: 40)), to: cache.fileURL(for: src))

        UnreachableHostURLProtocol.reset()

        let builder = OnlineProviderAttributedStringBuilder(
            provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
            renderSize: CGSize(width: 320, height: 480),
            imageCacheDirectory: roots.textImagesDirectory(bookId: bookId),
            imageSession: UnreachableHostURLProtocol.session
        )

        let result = try await builder.buildChapter(
            at: 0,
            settings: Self.renderSettings(),
            themeTextColor: .label,
            themeBackgroundColor: .systemBackground
        )

        #expect(result.attributedString.string.contains("\u{FFFC}"))
        #expect(UnreachableHostURLProtocol.requestCount == 0)
    }

    @Test("同一本书相同 URL 但请求选项变化时，不复用原请求的离线图片")
    func changedRequestVariantCannotReadPreviousImage() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let id = UUID()
        let src = "https://plates.example/\(id.uuidString).png"
        let downloader = StubOfflineImageDownloader(
            payload: Self.pngData(pixels: CGSize(width: 40, height: 30)), failingURLs: [])
        let store = OfflineChapterStore(roots: roots, imageDownloader: downloader)
        let saved = await store.persistTextImages(OfflineTextImageRequest(
            bookId: id, images: [OfflineMangaImageRequest(sourceURL: src, headers: ["User-Agent": "fixture-A"])]))
        try #require(saved == 1)
        UnreachableHostURLProtocol.reset()
        let builder = OnlineProviderAttributedStringBuilder(
            provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
            renderSize: CGSize(width: 320, height: 480),
            imageDecode: { _, _ in
                Issue.record("不应把旧请求的图片交给新请求的解码器")
                return nil
            },
            imageHeaders: ["User-Agent": "fixture-B"],
            imageCacheDirectory: roots.textImagesDirectory(bookId: id),
            imageSession: UnreachableHostURLProtocol.session)
        let result = try await builder.buildChapter(at: 0, settings: Self.renderSettings(),
            themeTextColor: .label, themeBackgroundColor: .systemBackground)
        #expect(UnreachableHostURLProtocol.requestCount == 1)
        #expect(result.imagePage == nil)
    }

    @Test("旧图保留但不参与读取；换源、换登录状态不能命中旧分区")
    func legacyAndOtherScopesCannotSupplyImages() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let id = UUID()
        let directory = roots.textImagesDirectory(bookId: id)
        let src = "https://plates.example/\(id).png"
        let bytes = Self.pngData(pixels: CGSize(width: 40, height: 30))
        let cache = OnlineImageDiskCache(directory: directory)
        let oldName = SHA256.hash(data: Data(src.utf8)).map { String(format: "%02x", $0) }.joined() + ".png"
        let oldFile = directory.appendingPathComponent(oldName)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try bytes.write(to: oldFile)
        #expect(!cache.contains(src))
        let key = "https://source.example/\(id)"
        let first = OnlineImageScope(sourceID: id, sourceKey: key)
        let headers = ["User-Agent": "fixture-A"]
        let downloader = StubOfflineImageDownloader(payload: bytes)
        let store = OfflineChapterStore(roots: roots, imageDownloader: downloader)
        let request = OfflineTextImageRequest(bookId: id, images: [.init(sourceURL: src, headers: headers)], scope: first)
        try #require(await store.persistTextImages(request) == 1)
        #expect(cache.contains(src, headers: ["user-agent": "fixture-A"], scope: first))
        #expect(!cache.contains(src, headers: headers, scope: .init(sourceID: UUID(), sourceKey: key)))
        func renders(_ scope: OnlineImageScope, expected: Data? = nil) async throws -> Bool {
            let probe = ImageBytesProbe()
            let builder = OnlineProviderAttributedStringBuilder(
                provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
                renderSize: CGSize(width: 320, height: 480),
                imageDecode: { data, _ in await probe.record(data); return data },
                imageHeaders: headers,
                imageScope: scope, imageCacheDirectory: directory, imageSession: UnreachableHostURLProtocol.session)
            let result = try await builder.buildChapter(at: 0, settings: Self.renderSettings(),
                themeTextColor: .label, themeBackgroundColor: .systemBackground)
            let decoded = await probe.bytes
            #expect(decoded == expected)
            return decoded != nil && result.attributedString.string.contains("\u{FFFC}")
        }
        UnreachableHostURLProtocol.reset()
        #expect(try await renders(first, expected: bytes))
        #expect(UnreachableHostURLProtocol.requestCount == 0)
        LoginManager.shared.invalidateRuntimeAccess(sourceUrl: key, expectedRevision: 0)
        #expect(try await !renders(first))
        #expect(UnreachableHostURLProtocol.requestCount == 0)
        LoginManager.shared.removeLoginHeader(sourceUrl: key)
        let next = OnlineImageScope(sourceID: id, sourceKey: key)
        #expect(first.loginPartition != next.loginPartition)
        #expect(try await !renders(next))
        #expect(UnreachableHostURLProtocol.requestCount == 1)
        let fresh = Self.pngData(pixels: CGSize(width: 64, height: 48))
        UnreachableHostURLProtocol.reset(response: fresh)
        #expect(try await renders(next, expected: fresh))
        #expect(UnreachableHostURLProtocol.requestCount == 1)
        UnreachableHostURLProtocol.reset()
        #expect(try await renders(next, expected: fresh))
        #expect(UnreachableHostURLProtocol.requestCount == 0)
        #expect(try Data(contentsOf: cache.fileURL(for: src, headers: headers, scope: next)) == fresh)
        #expect(try Data(contentsOf: oldFile) == bytes)
    }

    @Test("缓存图片解码期间登录失效，不得再发起旧请求")
    func loginChangeWhileDecodingStopsFetch() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let id = UUID()
        let key = "https://plates.example/\(id)"
        let src = key + ".png"
        let scope = OnlineImageScope(sourceID: id, sourceKey: key)
        let directory = roots.textImagesDirectory(bookId: id)
        let cache = OnlineImageDiskCache(directory: directory)
        try cache.write(Self.pngData(pixels: CGSize(width: 60, height: 40)),
                        to: cache.fileURL(for: src, scope: scope))
        UnreachableHostURLProtocol.reset()
        let builder = OnlineProviderAttributedStringBuilder(
            provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
            renderSize: CGSize(width: 320, height: 480),
            imageDecode: { data, _ in
                LoginManager.shared.invalidateRuntimeAccess(sourceUrl: key, expectedRevision: 0)
                return data
            },
            imageScope: scope, imageCacheDirectory: directory, imageSession: UnreachableHostURLProtocol.session)
        let result = try await builder.buildChapter(at: 0, settings: Self.renderSettings(),
            themeTextColor: .label, themeBackgroundColor: .systemBackground)
        #expect(!scope.isCurrent)
        #expect(result.imagePage?.image == nil)
        #expect(UnreachableHostURLProtocol.requestCount == 0)
    }

    @Test("同一来源的解码规则变化，读者不能沿用旧规则下载的图")
    func replacedDecodeRuleDoesNotReuseBytes() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        var source = BookSource(bookSourceUrl: "https://plates.example", bookSourceName: "合成书源")
        let id = UUID()
        let src = "https://plates.example/\(id).png"
        let scope = OnlineImageScope(sourceID: source.id, sourceKey: source.bookSourceUrl)
        let headers = BookCoverLoader.headers(sourceBaseURL: source.bookSourceUrl,
                                              sourceHeaders: await source.resolvedHeaders())
        let directory = roots.textImagesDirectory(bookId: id)
        let cache = OnlineImageDiskCache(directory: directory)
        try cache.write(Self.pngData(pixels: CGSize(width: 60, height: 40)),
                        to: cache.fileURL(for: src, headers: headers, scope: scope))
        source.ruleContent.imageDecode = "result"
        UnreachableHostURLProtocol.reset()
        let probe = ImageBytesProbe()
        let builder = OnlineProviderAttributedStringBuilder(
            provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
            renderSize: CGSize(width: 320, height: 480),
            imageDecode: { data, _ in await probe.record(data); return data },
            imageSource: source, imageScope: scope,
            imageCacheDirectory: directory, imageSession: UnreachableHostURLProtocol.session)
        _ = try await builder.buildChapter(at: 0, settings: Self.renderSettings(),
            themeTextColor: .label, themeBackgroundColor: .systemBackground)
        #expect(await probe.bytes == nil)
        #expect(UnreachableHostURLProtocol.requestCount == 1)
    }

    @Test("外域插图不继承来源私有请求头，图片显式选项仍生效", arguments: [false, true])
    func remoteImageHeaderScope(explicit: Bool) async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        var source = BookSource(bookSourceUrl: "https://source.example", bookSourceName: "合成书源")
        source.header = #"{"X-Fixture":"source"}"#
        let id = UUID()
        let src = OnlineImageRequestOptions.encoding(src: "https://plates.example/\(id).png",
                                                     headers: explicit ? ["X-Fixture": "image"] : [:])
        UnreachableHostURLProtocol.reset()
        let builder = OnlineProviderAttributedStringBuilder(
            provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
            renderSize: CGSize(width: 320, height: 480), imageSource: source,
            imageScope: .init(sourceID: source.id, sourceKey: source.bookSourceUrl),
            imageCacheDirectory: roots.textImagesDirectory(bookId: id), imageSession: UnreachableHostURLProtocol.session)
        _ = try await builder.buildChapter(at: 0, settings: Self.renderSettings(),
            themeTextColor: .label, themeBackgroundColor: .systemBackground)
        #expect(UnreachableHostURLProtocol.requestCount == 1)
        #expect(UnreachableHostURLProtocol.fixtureHeader == (explicit ? "image" : nil))
    }

    @Test("阅读和离线下载跨域重定向均不能转发原地址的私有请求头", arguments: [false, true])
    func imageRedirectDropsPrivateHeaders(offline: Bool) async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let data = Self.pngData(pixels: CGSize(width: 40, height: 30))
        let destination = try VideoStillFixtureServer(directory: .temporaryDirectory, routes: [
            "/end.png": .init(body: data, type: "image/png")
        ], maximumRequests: 2)
        let end = try await destination.start().appendingPathComponent("end.png")
        defer { destination.stop() }
        let origin = try VideoStillFixtureServer(directory: .temporaryDirectory, routes: [
            "/plate.png": .init(body: Data(), status: "302 Found",
                headers: ["Location": end.absoluteString], requiredHeaders: ["x-fixture": "scoped"])
        ], maximumRequests: 2)
        let base = try await origin.start()
        defer { origin.stop() }
        let src = base.appendingPathComponent("plate.png").absoluteString
        let id = UUID()
        let scope = OnlineImageScope(sourceID: id, sourceKey: base.absoluteString)
        if offline {
            let store = OfflineChapterStore(roots: roots)
            let request = OfflineTextImageRequest(bookId: id,
                images: [.init(sourceURL: src, headers: ["X-Fixture": "scoped"])], scope: scope)
            #expect(await store.persistTextImages(request) == 1)
        } else {
            let probe = ImageBytesProbe()
            let builder = OnlineProviderAttributedStringBuilder(
                provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
                renderSize: CGSize(width: 320, height: 480),
                imageDecode: { data, _ in await probe.record(data); return data },
                imageHeaders: ["X-Fixture": "scoped"],
                imageScope: scope, imageCacheDirectory: roots.textImagesDirectory(bookId: id))
            let result = try await builder.buildChapter(at: 0, settings: Self.renderSettings(),
                themeTextColor: .label, themeBackgroundColor: .systemBackground)
            #expect(await probe.bytes == data)
            #expect(result.attributedString.string.contains("\u{FFFC}"))
        }
        #expect(origin.requests.count == 1)
        #expect(destination.requests.count == 1)
        #expect(destination.requests.first?.headers["x-fixture"] == nil)
    }

    @Test("a cache miss still goes to the network")
    func cacheMissFallsThroughToTheFetch() async throws {
        let (roots, cleanup) = Self.temporaryRoots()
        defer { cleanup() }
        let bookId = UUID()
        let src = "https://plates.example/\(UUID().uuidString).png"

        UnreachableHostURLProtocol.reset()

        let builder = OnlineProviderAttributedStringBuilder(
            provider: SingleHTMLChapterProvider(html: "<p><img src=\"\(src)\"></p>"),
            renderSize: CGSize(width: 320, height: 480),
            imageCacheDirectory: roots.textImagesDirectory(bookId: bookId),
            imageSession: UnreachableHostURLProtocol.session
        )

        _ = try await builder.buildChapter(
            at: 0,
            settings: Self.renderSettings(),
            themeTextColor: .label,
            themeBackgroundColor: .systemBackground
        )

        #expect(UnreachableHostURLProtocol.requestCount == 1)
    }
}

// MARK: - Fixtures

private final class SingleHTMLChapterProvider: BookContentProvider {
    private let html: String

    init(html: String) {
        self.html = html
    }

    var totalChapters: Int { 1 }

    func chapterTitle(at index: Int) -> String { "第一卷 插图" }

    func contentForChapter(index: Int) async throws -> ChapterContentPayload {
        ChapterContentPayload(
            index: 0,
            title: "第一卷 插图",
            plainText: "",
            body: .html(html),
            sourceHref: "https://example.invalid/chapter/1"
        )
    }
}

private actor StubOfflineImageDownloader: OfflineImageDownloading {
    private let payload: Data
    private let failingURLs: Set<String>
    private(set) var requestCount = 0
    private(set) var userAgents: [String] = []

    init(payload: Data, failingURLs: Set<String> = []) {
        self.payload = payload
        self.failingURLs = failingURLs
    }

    func response(for request: URLRequest) async throws -> OfflineImageResponse {
        requestCount += 1
        if let ua = request.value(forHTTPHeaderField: "User-Agent") {
            userAgents.append(ua)
        }
        let url = request.url?.absoluteString ?? ""
        guard !failingURLs.contains(url) else {
            return OfflineImageResponse(data: Data(), statusCode: 403, mimeType: "text/html")
        }
        return OfflineImageResponse(data: payload, statusCode: 200, mimeType: "image/png")
    }
}

private actor ImageBytesProbe {
    private(set) var bytes: Data?
    func record(_ data: Data) { bytes = data }
}

/// 默认离线，指定响应时模拟补下载。
private final class UnreachableHostURLProtocol: URLProtocol {
    /// A session that answers through this protocol. `URLProtocol.registerClass` reaches only
    /// `URLSession.shared`, which the app no longer uses (`ServerTrustPolicy`).
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [UnreachableHostURLProtocol.self]
        return URLSession(configuration: configuration)
    }()

    private static let lock = NSLock()
    nonisolated(unsafe) private static var requests = 0

    static var requestCount: Int { lock.withLock { requests } }

    nonisolated(unsafe) private static var marker: String?
    static var fixtureHeader: String? { lock.withLock { marker } }
    nonisolated(unsafe) private static var responseBody: Data?

    static func reset(response: Data? = nil) {
        lock.withLock { requests = 0; marker = nil; responseBody = response }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "plates.example"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let bytes = Self.lock.withLock {
            Self.requests += 1
            Self.marker = request.value(forHTTPHeaderField: "X-Fixture")
            return Self.responseBody
        }
        if let bytes, let url = request.url,
           let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil) {
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
    }

    override func stopLoading() {}
}
