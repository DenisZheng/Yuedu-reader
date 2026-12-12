import Combine
import Foundation

/// 系统与站内链接共用的源包导入状态机；先限额下载并分类，再进入对应业务的确认页。
/// 预览前不写库、不执行源脚本；取消和新请求使晚到结果失效。
@MainActor
final class BookSourceDeepLinkHandler: ObservableObject {
    enum Phase: Equatable {
        case idle
        case confirming(sourceURL: URL, maximumBytes: Int)
        case importing
        case reviewing
        case reviewingRSS(RSSImportReviewRequest)
        case succeeded(count: Int)
        case failed(message: String)
    }

    // 书源合集可能超过 RSS 单包上限；分类前需将响应读入内存，不套用本地文件的 512 MiB 上限。
    private static let bookPackDownloadLimit = 32 * 1024 * 1024

    @Published private(set) var phase: Phase = .idle
    let coordinator: BookSourceImportCoordinator
    let rssStore: RSSStore
    private let bookStore: BookSourceStore
    private let fetch: RSSImportService.Fetch?
    private var work: Task<Void, Never>?
    private var generation = 0

    init(bookStore: BookSourceStore = .shared, rssStore: RSSStore = .shared,
         fetch: RSSImportService.Fetch? = nil) {
        self.bookStore = bookStore
        self.rssStore = rssStore
        self.fetch = fetch
        self.coordinator = BookSourceImportCoordinator(store: bookStore)
    }

    func handle(url: URL) {
        if case .importing = phase { return }
        guard let sourceURL = BookSourceImportDeepLink.sourceURL(from: url), RSSImportService.validURL(sourceURL) else { return }
        cancel()
        // 链接类型只决定首包下载上限，仍按实际内容分流。
        let bookOrAuto = url.host?.lowercased() == "booksource"
            || ["/booksource", "/booksourceurl", "/auto"].contains(url.path.lowercased())
        let maximumBytes = bookOrAuto ? Self.bookPackDownloadLimit : RSSImportService.Limits().bytesPerDocument
        phase = .confirming(sourceURL: sourceURL, maximumBytes: maximumBytes)
    }

    func confirm() {
        guard case .confirming(let sourceURL, let maximumBytes) = phase else { return }
        generation &+= 1
        let revision = generation
        phase = .importing
        work = Task {
            defer { if revision == generation { work = nil } }
            do {
                let loaded = try await Self.read(sourceURL, maximumBytes: maximumBytes, bookStore: bookStore, fetch: fetch)
                try Task.checkCancellation()
                guard revision == generation else { return }
                switch loaded {
                case .books(let sources):
                    coordinator.present(sources: sources)
                    phase = .reviewing
                case .rss(let sources):
                    phase = .reviewingRSS(.init(input: .prepared(sources)))
                }
            } catch is CancellationError {
                if revision == generation { phase = .idle }
            } catch {
                guard revision == generation, !Task.isCancelled else { return }
                phase = .failed(message: (error as? RSSImportService.Issue)?.message
                    ?? DiagnosticRedactor.redact(error.localizedDescription))
            }
        }
    }

    func waitForWork() async { await work?.value }

    func cancel() {
        generation &+= 1
        work?.cancel()
        coordinator.cancel()
        phase = .idle
    }

    func commitReview() {
        guard case .reviewing = phase else { return }
        do { phase = .succeeded(count: try coordinator.confirmImport()) }
        catch { phase = .failed(message: DiagnosticRedactor.redact(error.localizedDescription)) }
    }

    func finish() { cancel() }

    private enum Loaded: Sendable { case books([BookSource]), rss(RSSImportService.Loaded) }

    @concurrent private static func read(_ url: URL, maximumBytes: Int, bookStore: BookSourceStore,
                                        fetch: RSSImportService.Fetch?) async throws -> Loaded {
        try Task.checkCancellation()
        let data: Data
        if let fetch { data = try await fetch(url, maximumBytes) }
        else { data = try await RSSImportService.download(url, maximumBytes: maximumBytes) }
        try Task.checkCancellation()
        guard data.count <= maximumBytes else { throw RSSImportService.Issue.responseTooLarge }
        guard !data.isEmpty else { throw BookSourceStore.ImportError.invalidData }
        let ext = url.pathExtension.isEmpty ? "json" : url.pathExtension
        switch try await SharedImportPayloadClassifier.classifyOffMain(data: data, fileExtension: ext, suggestedFilename: url.lastPathComponent) {
        case .rssLegadoJSON:
            // 即使网页把 RSS 标成书源，超限也要在预览和展开 sourceUrls 前失败。
            guard data.count <= RSSImportService.Limits().bytesPerDocument else { throw RSSImportService.Issue.responseTooLarge }
            return .rss(try await RSSImportService.load(.data(data), fetch: fetch))
        case .bookSource(let format):
            return .books(try bookStore.parseForImport(data: data, fileExtension: format))
        default:
            throw BookSourceStore.ImportError.invalidData
        }
    }
}
