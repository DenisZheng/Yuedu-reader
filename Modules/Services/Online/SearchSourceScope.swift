import Combine
import Foundation

struct SearchSourceScope: Equatable, Sendable {
    enum Mode: String, Equatable, Sendable {
        case all
        case custom
    }

    static let all = SearchSourceScope(mode: .all)

    var mode: Mode
    var selectedSourceURLs: Set<String>

    init(mode: Mode, selectedSourceURLs: Set<String> = []) {
        self.mode = mode
        self.selectedSourceURLs = selectedSourceURLs
    }

    struct Key: Equatable, Sendable {
        let revision: Int
        let scope: SearchSourceScope
    }

    struct Selection: Sendable {
        let key: Key
        let enabled: [BookSource]
        let selected: [BookSource]
    }

    @MainActor
    func prepare(in store: BookSourceStore) async -> Selection? {
        if !store.isLoaded { await store.waitUntilLoaded() }
        guard !Task.isCancelled else { return nil }
        let key = Key(revision: store.mutationRevision, scope: self)
        let result = await prepare(store.sources, key: key)
        guard !Task.isCancelled, store.mutationRevision == key.revision else { return nil }
        return result
    }

    @concurrent
    private func prepare(_ sources: [BookSource], key: Key) async -> Selection {
        let enabled = sources.filter(\.enabled)
        return Selection(key: key, enabled: enabled, selected: resolveEnabled(enabled))
    }

    func resolvedSources(from sources: [BookSource]) -> [BookSource] {
        resolveEnabled(sources.filter(\.enabled))
    }

    private func resolveEnabled(_ enabled: [BookSource]) -> [BookSource] {
        guard mode == .custom else { return enabled }
        return enabled.filter { source in
            let key = Self.sourceKey(for: source)
            return !key.isEmpty && selectedSourceURLs.contains(key)
        }
    }

    static func sourceKey(for source: BookSource) -> String {
        source.bookSourceUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
final class SearchSourceScopeStore: ObservableObject {
    static let shared = SearchSourceScopeStore()

    @Published private(set) var scope: SearchSourceScope

    private enum Keys {
        static let mode = "yd_search_source_scope_mode"
        static let selectedURLs = "yd_search_source_scope_selected_urls"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let mode = defaults.string(forKey: Keys.mode)
            .flatMap(SearchSourceScope.Mode.init(rawValue:)) ?? .all
        let selectedURLs = Set(defaults.stringArray(forKey: Keys.selectedURLs) ?? [])
        scope = SearchSourceScope(mode: mode, selectedSourceURLs: selectedURLs)
    }

    func save(_ newScope: SearchSourceScope) {
        scope = newScope
        defaults.set(newScope.mode.rawValue, forKey: Keys.mode)
        defaults.set(newScope.selectedSourceURLs.sorted(), forKey: Keys.selectedURLs)
    }
}
