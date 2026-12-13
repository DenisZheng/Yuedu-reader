import BackgroundTasks
import Foundation

/// Foreground and background refresh share the same fetch, merge, and notification path.
@MainActor
enum RSSFeedRefreshService {
    /// 前后台共用提交点；调用者先验证其分页generation，本方法再验证源配置/认证票据。
    @discardableResult
    static func apply(_ fetcher: RSSFetcher, source: RSSSource, ticket: RSSRequestTicket, store: RSSStore,
                      scope: RSSArticleScope = .feed, append: Bool = false,
                      privacyModeAtRequestStart: Bool = false,
                      notify: @MainActor ([RSSArticleRecord], RSSSource) -> Void = { RSSNotificationManager.shared.notifyNewArticles($0, source: $1) }) -> Bool {
        guard !Task.isCancelled, fetcher.error == nil, store.accepts(ticket),
              let latestSource = store.source(id: source.id), latestSource.matchesRuntimeContract(of: source),
              let response = fetcher.response else { return false }
        store.applyResolvedFeedURL(fetcher.resolvedFeedURL, homepageURL: fetcher.resolvedHomepageURL, to: source.id)
        let added = store.applyFeedResponse(response, for: source.id, scope: scope, append: append,
                                             privacyModeAtRequestStart: privacyModeAtRequestStart)
        notify(added, store.source(id: source.id) ?? source)
        return true
    }

    @discardableResult
    static func refreshAll(
        store: RSSStore = .shared,
        sourceIDs: Set<String>? = nil,
        privacy: PrivacySettingsStore = .shared,
        makeFetcher: @MainActor () -> RSSFetcher = { RSSFetcher() },
        notify: @MainActor ([RSSArticleRecord], RSSSource) -> Void = {
            RSSNotificationManager.shared.notifyNewArticles($0, source: $1)
        },
        onProgress: @MainActor (Int, Int) -> Void = { _, _ in }
    ) async -> Bool {
        await store.waitUntilLoaded()
        guard !Task.isCancelled else { return false }
        let succeeded = await store.performRefreshBatch {
            await refreshEach(store: store, sourceIDs: sourceIDs, privacy: privacy, makeFetcher: makeFetcher, notify: notify, onProgress: onProgress)
        }
        return succeeded && !store.persistenceFailed
    }

    private static func refreshEach(
        store: RSSStore,
        sourceIDs: Set<String>?,
        privacy: PrivacySettingsStore,
        makeFetcher: @MainActor () -> RSSFetcher,
        notify: @MainActor ([RSSArticleRecord], RSSSource) -> Void,
        onProgress: @MainActor (Int, Int) -> Void
    ) async -> Bool {
        let sources = store.sources.filter {
            $0.enabled && !$0.opensAsWebPage && !privacy.isRSSSourceLocked($0)
                && (sourceIDs?.contains($0.id) ?? true)
        }
        onProgress(0, sources.count)
        var succeeded = true
        for (index, source) in sources.enumerated() {
            guard !Task.isCancelled else { return false }
            // A source may have been removed or disabled while the preceding feed loaded.
            guard let current = store.source(id: source.id), current.enabled else {
                onProgress(index + 1, sources.count)
                continue
            }
            guard let ticket = store.requestTicket(for: source.id) else { continue }
            let fetcher = makeFetcher()
            await fetcher.fetchItems(from: current,
                                     metadata: current.hasSortCategories || current.isLegadoRuleBased ? nil : store.feedMetadata(for: source.id),
                                     owner: store, resolveEntry: false)
            guard !Task.isCancelled else { return false }
            guard store.accepts(ticket), let refreshedSource = store.source(id: source.id),
                  refreshedSource.matchesRuntimeContract(of: current) else {
                onProgress(index + 1, sources.count)
                continue
            }
            if let error = fetcher.error {
                succeeded = false
                AppLogger.network("RSS refresh failed", context: ["source": source.id, "error": DiagnosticRedactor.redact(error)], level: .warning)
            } else if fetcher.response != nil {
                if !apply(fetcher, source: current, ticket: ticket, store: store,
                          scope: fetcher.listPage?.scope ?? .feed, notify: notify) { succeeded = false }
            } else { succeeded = false }
            onProgress(index + 1, sources.count)
        }
        return succeeded && !Task.isCancelled
    }
}

@MainActor
final class RSSBackgroundRefresh {
    static let shared = RSSBackgroundRefresh()
    static let identifier = "com.yuedu.rss.feedRefresh"

    private(set) var isRegistered = false

    private init() {}

    /// Called exactly once from didFinishLaunching, before UIKit completes launch.
    func register() {
        guard !isRegistered else { return }
        isRegistered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { task in
            // The registration above explicitly delivers the callback on the main queue.
            MainActor.assumeIsolated { self.handle(task) }
        }
        if !isRegistered {
            AppLogger.network("RSS background refresh registration failed", level: .error)
        }
    }

    func schedule() {
        guard isRegistered else { return }
        guard RSSStore.shared.sources.contains(where: { $0.enabled && !$0.opensAsWebPage }) else {
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.identifier)
            return
        }
        let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
        request.earliestBeginDate = Date(timeIntervalSinceNow: 60 * 60)
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            AppLogger.network("Failed to schedule background refresh: \(error.localizedDescription)", level: .warning)
        }
    }

    private func handle(_ task: BGTask) {
        let work = Task {
            await RSSStore.shared.waitUntilLoaded()
            schedule()
            let succeeded = await RSSFeedRefreshService.refreshAll()
            task.setTaskCompleted(success: succeeded && !Task.isCancelled)
        }
        // Cancellation reaches URLSession and stops the loop before another feed or write.
        // Only the work task completes BGTask, including the expiration path.
        task.expirationHandler = { work.cancel() }
    }
}
