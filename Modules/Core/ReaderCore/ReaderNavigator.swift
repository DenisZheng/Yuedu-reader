import Combine
import CoreGraphics
import Foundation

// MARK: - Page Direction

enum PageDirection {
    case prev
    case next
}

// MARK: - Page Turn Command

/// Explicit page-turn intent (tap zones, volume keys). Carried as a SwiftUI value
/// into the paged representable, which executes it exactly once (tracked by
/// `version`). This replaces the old implicit channel where the executor compared
/// the `currentPage` binding against the visible page and issued "correction"
/// transitions — the mechanism behind the oscillation bug family. The binding is
/// display output only; commands and the Navigator-owned external target are the
/// only inputs that move pages.
///
/// A turn is one step — a page, or a spread — not a destination. The executor takes
/// it from where the reader really is: the page on screen, or the page a turn still
/// playing is headed for, numbered by the pagination live when it runs. A destination
/// computed at the tap could disagree with the page on screen — the binding lags a
/// swipe, a chapter landing renumbers every page after it — and the executor set a
/// target that was not the visible page's neighbour without animation: the 仿真 curl
/// lost its animation, or the reader jumped to a page it never asked for. Jumps
/// (目錄, the progress slider) are the external target's path, never a command.
struct ReaderPageTurnCommand: Equatable {
    enum Step: Equatable {
        case forward
        case backward
    }

    let step: Step
    let animated: Bool
    let version: UInt
    /// 自动阅读请求需要由分页宿主确认真实落地。
    var isAutoRead = false
}

// MARK: - TransitionToken

@MainActor
final class TransitionToken: Identifiable {
    let id = UUID()
    let createdAt: CFAbsoluteTime = CFAbsoluteTimeGetCurrent()
    private(set) var isSettled = false

    private static let watchdogTimeout: CFAbsoluteTime = 2.5

    func settle() {
        isSettled = true
    }

    var hasTimedOut: Bool {
        !isSettled && (CFAbsoluteTimeGetCurrent() - createdAt) >= Self.watchdogTimeout
    }
}

// MARK: - ReaderNavigator

@MainActor
final class ReaderNavigator: ObservableObject {
    @Published private(set) var sessionStore: ReaderSessionStore

    private let positionStore: (any ReadingPositionStore)?
    private let readerLease: JSONFileReadingPositionStore.ReaderLease?
    private let bookId: String
    private var saveTask: Task<Void, Never>?
    private var folderTXTEvidence: FolderTXTSaveEvidence?
    private var saveGeneration: UInt64 = 0
    private var hasPersistableMove = false
    private var savedCurrentMove = false
    private var pendingScrollMotion = false
    private let debounceInterval: UInt64 = 300_000_000

    // In-flight transition tracking
    private(set) var externalTargetPosition: CoreTextReadingPosition?
    private(set) var inFlightToken: TransitionToken?
    private var pendingTarget: CoreTextReadingPosition?

    init(
        initialState: ReaderPresentationState,
        positionStore: (any ReadingPositionStore)? = nil,
        bookId: String
    ) {
        self.sessionStore = ReaderSessionStore(initialState: initialState)
        self.positionStore = positionStore
        self.readerLease = (positionStore as? JSONFileReadingPositionStore)?.retainReaderLease(for: bookId)
        self.bookId = bookId
    }

    var state: ReaderPresentationState {
        sessionStore.state
    }

    var currentLocation: CoreTextReadingPosition {
        state.location.coreTextPosition
    }

    // MARK: - Unified Navigation API

    /// The single entry point for all programmatic navigation.
    /// Sets the external target and triggers the caller to execute the transition.
    func go(to position: CoreTextReadingPosition) {
        issueToken()
        externalTargetPosition = position
    }

    /// Page turn intent. Stores the target; the UI layer executes the PVC transition.
    func turnPage(_ direction: PageDirection) {
        // Direction is resolved into a concrete page by the PVC layer.
        // Navigator tracks the in-flight token so the coordinator can match events.
        issueToken()
    }

    /// Called when the user begins an interactive gesture (drag/pan on PVC).
    func handleGestureWillBegin() {
        issueToken()
    }

    /// Called when an interactive gesture settles on a page.
    func handleGestureSettled(at position: CoreTextReadingPosition) {
        settleCurrentToken()
        externalTargetPosition = nil
        move(to: ReaderLocation(position, source: .settledPage))
    }

    /// Called when a programmatic transition completes.
    func notifyTransitionCompleted(at position: CoreTextReadingPosition) {
        settleCurrentToken()
        if externalTargetPosition != nil,
           position.spineIndex == externalTargetPosition?.spineIndex,
           position.charOffset == externalTargetPosition?.charOffset {
            externalTargetPosition = nil
        }
        move(to: ReaderLocation(position, source: .settledPage))
    }

    /// Check watchdog and force-settle if the current token has timed out.
    /// Returns true if a forced settle occurred.
    func checkWatchdog() -> Bool {
        guard let token = inFlightToken, token.hasTimedOut else { return false }
        AppLogger.render("⟐ pageTurn watchdog navigator token=\(token.id) timeout — forcing settle")
        settleCurrentToken()
        externalTargetPosition = nil
        return true
    }

    // MARK: - Existing APIs (delegated to sessionStore)

    @discardableResult
    func restore() async -> ReaderLocation {
        guard let positionStore else { return state.location }
        if let files = positionStore as? JSONFileReadingPositionStore, let readerLease {
            return applyRestored(await files.load(for: bookId, readerLease: readerLease))
        }
        return applyRestored(await positionStore.load(for: bookId))
    }

    @discardableResult
    func restoreSync() -> ReaderLocation {
        if let files = positionStore as? JSONFileReadingPositionStore, let readerLease {
            return applyRestored(files.loadSync(for: bookId, readerLease: readerLease))
        }
        return applyRestored(positionStore?.loadSync(for: bookId))
    }

    private func applyRestored(_ position: CoreTextReadingPosition?) -> ReaderLocation {
        guard let saved = position else { return state.location }
        let location = ReaderLocation(saved, source: .restored)
        invalidateFolderTXTEvidence()
        sessionStore.move(to: location)
        return location
    }

    func settle(
        at position: CoreTextReadingPosition,
        pageIndex: Int?,
        totalPages: Int?,
        persist: Bool = true,
        folderTXTEvidence: FolderTXTSaveEvidence? = nil
    ) {
        move(
            to: location(
                for: position,
                source: .settledPage,
                pageIndex: pageIndex,
                totalPages: totalPages
            ),
            persist: persist,
            folderTXTEvidence: folderTXTEvidence
        )
    }

    func jump(
        to position: CoreTextReadingPosition,
        pageIndex: Int? = nil,
        totalPages: Int? = nil,
        isEstimated: Bool = false
    ) {
        move(
            to: location(
                for: position,
                source: .jump,
                pageIndex: pageIndex,
                totalPages: totalPages,
                isEstimated: isEstimated
            )
        )
    }

    func switchMode(to position: CoreTextReadingPosition) {
        move(to: ReaderLocation(position, source: .modeSwitch))
    }

    // 在手指或自动阅读实际移动时取得写入权，生命周期采样只能沿用，不能抢回。
    func noteScrollMotion() {
        guard !pendingScrollMotion else { return }
        pendingScrollMotion = true
        if let readerLease, !readerLease.isCurrentWriter {
            hasPersistableMove = false
            savedCurrentMove = false
            saveGeneration &+= 1
            saveTask?.cancel()
            _ = readerLease.advanceSaveGeneration()
        }
    }

    var canPublishPosition: Bool {
        hasPersistableMove && (readerLease?.isCurrentWriter ?? true)
    }

    @discardableResult
    func captureScrollPositionForLifecycleSave(_ position: CoreTextReadingPosition) -> Bool {
        guard pendingScrollMotion else { return false }
        pendingScrollMotion = false
        guard position != currentLocation, readerLease?.isCurrentWriter ?? true else { return false }
        move(to: ReaderLocation(position, source: .scrollCommit), claimWrite: false)
        return true
    }

    func scrollCommit(to position: CoreTextReadingPosition) {
        move(to: ReaderLocation(position, source: .scrollCommit))
    }

    func internalLink(to position: CoreTextReadingPosition, pageIndex: Int?, totalPages: Int?) {
        move(
            to: location(
                for: position,
                source: .internalLink,
                pageIndex: pageIndex,
                totalPages: totalPages
            )
        )
    }

    func restore(to position: CoreTextReadingPosition, pageIndex: Int? = nil, totalPages: Int? = nil, isEstimated: Bool = false) {
        move(
            to: location(
                for: position,
                source: .restored,
                pageIndex: pageIndex,
                totalPages: totalPages,
                isEstimated: isEstimated
            ),
            persist: false
        )
    }

    func updateAppearance(_ appearance: ReaderAppearance) {
        sessionStore.updateAppearance(appearance)
    }

    func updateViewport(_ size: CGSize) {
        sessionStore.updateViewport(size)
    }

    func updateDirection(_ direction: ReaderReadingDirection) {
        sessionStore.updateDirection(direction)
    }

    func switchPagingStyle(_ style: ReaderPagingStyle) {
        sessionStore.switchPagingStyle(style)
    }

    func updateSpreadMode(_ spreadMode: ReaderSpreadMode) {
        sessionStore.updateSpreadMode(spreadMode)
    }

    @discardableResult
    func flush() async -> Bool {
        guard hasPersistableMove, let positionStore else { return false }
        if !savedCurrentMove {
            saveTask?.cancel()
            saveGeneration &+= 1
            let leaseGeneration = readerLease?.advanceSaveGeneration(claimWrite: false)
            await persist(positionStore, generation: saveGeneration, leaseGeneration: leaseGeneration)
        }
        guard savedCurrentMove,
              readerLease.map(\.isCurrentWriter) ?? true else { return false }
        let generation = saveGeneration
        await positionStore.flush(for: bookId)
        if let files = positionStore as? JSONFileReadingPositionStore, let readerLease,
           !(await files.confirmsPublication(for: bookId, lease: readerLease)) { return false }
        return generation == saveGeneration && savedCurrentMove && canPublishPosition
    }

    private func persist(_ store: any ReadingPositionStore, generation: UInt64, leaseGeneration: UInt64?) async {
        guard generation == saveGeneration, !Task.isCancelled else { return }
        let position = state.location.coreTextPosition
        if let fileStore = store as? JSONFileReadingPositionStore {
            let proof = await folderTXTEvidence?.proof(for: position)
            guard generation == saveGeneration, !Task.isCancelled else { return }
            let result = await fileStore.save(position, for: bookId, folderTXTProof: proof,
                                              readerLease: readerLease, expectedGeneration: leaseGeneration)
            guard result == .saved else { return }
        } else {
            await store.save(position, for: bookId)
        }
        if generation == saveGeneration { savedCurrentMove = true }
    }

    /// A new load retires the old renderer's evidence before building another map.
    func invalidateFolderTXTEvidence() {
        folderTXTEvidence = nil
        pendingScrollMotion = false
        hasPersistableMove = false
        savedCurrentMove = false
        saveGeneration &+= 1
        _ = readerLease?.advanceSaveGeneration(claimWrite: false)
        saveTask?.cancel()
    }

    var folderTXTSaveGeneration: UInt64? { readerLease?.currentSaveGeneration }

    func commitVerifiedFolderTXTPosition(_ pending: FolderTXTPendingPosition,
                                         actualProof: FolderTXTPositionProof, bookID: UUID, expectedGeneration: UInt64) -> FolderSyncPositionReceipt {
        guard bookID.uuidString == bookId, let readerLease,
              let fileStore = positionStore as? JSONFileReadingPositionStore else { return .conflict }
        return fileStore.commitVerifiedFolderTXTPosition(pending, actualProof: actualProof,
            bookID: bookID, readerLease: readerLease, expectedGeneration: expectedGeneration)
    }

    func clearExternalTarget() {
        externalTargetPosition = nil
    }

    // MARK: - Private

    private func issueToken() {
        if let token = inFlightToken, !token.isSettled {
            // Previous transition still in-flight. Let the old token be;
            // the new token takes over. If the old one times out, watchdog
            // will ignore it since it's no longer current.
        }
        inFlightToken = TransitionToken()
        pendingTarget = nil
    }

    private func settleCurrentToken() {
        inFlightToken?.settle()
        inFlightToken = nil
        pendingTarget = nil
    }

    private func move(to location: ReaderLocation, persist: Bool = true, claimWrite: Bool = true,
                      folderTXTEvidence evidence: FolderTXTSaveEvidence? = nil) {
        pendingScrollMotion = false
        sessionStore.move(to: location)
        folderTXTEvidence = evidence
        saveGeneration &+= 1
        let generation = saveGeneration
        let leaseGeneration = readerLease?.advanceSaveGeneration(claimWrite: persist && claimWrite)
        hasPersistableMove = persist
        savedCurrentMove = false
        saveTask?.cancel()
        guard persist, let positionStore else { return }
        saveTask = Task {
            // convention-allow: timing-wait debounce: 连续移动只保存最后一次位置
            do { try await Task.sleep(nanoseconds: debounceInterval) }
            catch { return }
            await self.persist(positionStore, generation: generation, leaseGeneration: leaseGeneration)
        }
    }

    private func location(
        for position: CoreTextReadingPosition,
        source: ReaderLocation.Source,
        pageIndex: Int?,
        totalPages: Int?,
        isEstimated: Bool = false
    ) -> ReaderLocation {
        let fraction: Double?
        if let pageIndex, let totalPages, totalPages > 1 {
            fraction = Double(pageIndex) / Double(totalPages - 1)
        } else {
            fraction = nil
        }
        return ReaderLocation(
            position,
            source: source,
            isEstimated: isEstimated,
            progression: ReaderLocation.Progression(
                pageIndex: pageIndex,
                totalPages: totalPages,
                fraction: fraction
            )
        )
    }
}
