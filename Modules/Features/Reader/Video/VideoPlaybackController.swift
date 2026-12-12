import AVFoundation
import AVKit
import MediaPlayer
import Observation
import UIKit

/// One video book's playback: which episode plays, where it is, and what comes next.
///
/// The position lives in the audiobook fields (`audioChapterIndex`, `audioTimeSeconds`) — one
/// position scheme for both timed kinds. A book that is not on the shelf keeps it in memory
/// only, as the audiobook player's transient books do. A source script's single link
/// (`java.openVideoPlayer`) plays as a video of one episode, its position kept per link.
@MainActor
@Observable
final class VideoPlaybackController {
    enum Phase: Equatable {
        case loading
        case playing
        case paused
        /// The last episode of the last 線路 has finished.
        case ended
        case failed(String)
    }

    /// Speeds the speed menu offers (legado-E / MD3: 0.5–3.0).
    private static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2, 3]
    private static let longPressRate: Float = 3
    // AVFoundation 会让超过 2× 的 HLS 进入跳帧扫描，不能保持正常音轨。
    private static let streamRateLimit: Float = 2

    let player = AVPlayer()
    let guide: VideoEpisodeGuide
    private(set) var book: ReadingBook
    private(set) var chapterIndex: Int
    private(set) var phase: Phase = .loading
    private(set) var currentTime: Double = 0
    private(set) var duration: Double = 0
    /// The span the timeline and a swipe across the picture can seek in; `nil` while the stream
    /// has no seekable span (still loading, or live with no window to go back in).
    private(set) var seekableRange: ClosedRange<Double>?
    /// The speed the player keeps; a long press only lends it another for a while.
    private var rate: Float = 1
    private(set) var isLongPressing = false
    /// 当前媒体是否为流；识别完成前以流的安全速度播放。
    private(set) var isStream: Bool?
    /// The picture's size once the stream reports it; the player turns to match it.
    private(set) var pictureSize: CGSize?

    private enum Source {
        /// A book's episodes, resolved through the chapter cache; `persists` for a shelf book.
        case book(BookStore, persists: Bool)
        /// A script's link, played as it is.
        case link(VideoStream)
        /// A persisted attachment of one RSS article (not a book/chapter identity).
        case rss(RSSStore, articleID: String?, attachmentKey: String, VideoStream)
    }

    private var source: Source
    @ObservationIgnored private var mediaResources: RSSMediaResourceSession?
    /// 规则解析得到的RSS媒体地址可能是会过期的签名URL；失败时按Legado重新打开的语义重新求值一次，
    /// 不复用旧地址。附件/脚本链接没有可重算的来源，保持原地址并报告失败。
    typealias RSSRefresh = @MainActor () async throws -> (VideoStream, RSSMediaResourceSession)
    @ObservationIgnored private var rssRefresh: RSSRefresh?
    private var rssStreamStale = false
    private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var streamKindTask: Task<Void, Never>?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var sizeObservation: NSKeyValueObservation?
    private var timelineObservations: [NSKeyValueObservation] = []
    /// Where the episode being loaded opens, applied once it is ready to play.
    private var pendingSeek: Double = 0
    @ObservationIgnored private var isRSSSeeking = false
    @ObservationIgnored private var rssSeekRevision: UInt64 = 0
    /// The episode whose link was already resolved again after failing to play: legado
    /// refreshes a failed link once (`retryOnPlayError`), then reports the failure.
    private var refetchedChapter: Int?
    private var lastSavedTime: Double = 0
    private var closed = false
    private var heldForBackground = false
    private var nowPlayingSession: MPNowPlayingSession?
    /// Not state the screen shows; set while the picture's layer is made.
    @ObservationIgnored private var pictureInPicture: AVPictureInPictureController?
    private let pictureInPictureDelegate = VideoPictureInPictureDelegate()

    /// `book` must carry its table of contents (`BookStore.readingBook(id:)`).
    init(book: ReadingBook, store: BookStore, persists: Bool) {
        self.book = book
        self.source = .book(store, persists: persists)
        self.guide = VideoEpisodeGuide(chapters: book.onlineChapters ?? [])
        self.chapterIndex = guide.resumeEpisode(saved: book.audioChapterIndex) ?? 0
        player.automaticallyWaitsToMinimizeStalling = true
    }

    /// A script's link, opening where it was left (`VideoLinkPositions`).
    init(link: VideoStream, title: String) {
        var book = ReadingBook(title: title, author: "", contentFilename: "")
        book.onlineChapters = [OnlineChapterRef(index: 0, title: title, url: link.url.absoluteString)]
        book.audioChapterIndex = 0
        book.audioTimeSeconds = VideoLinkPositions.time(for: link.url) ?? 0
        self.book = book
        self.source = .link(link)
        self.guide = VideoEpisodeGuide(chapters: book.onlineChapters ?? [])
        self.chapterIndex = 0
        player.automaticallyWaitsToMinimizeStalling = true
    }

    /// An RSS article attachment, with progress owned by RSSStore and keyed by its stable attachment key.
    init(rss store: RSSStore, articleID: String?, attachmentKey: String, stream: VideoStream, title: String,
         resources: RSSMediaResourceSession? = nil, refresh: RSSRefresh? = nil) {
        self.rssRefresh = refresh
        var book = ReadingBook(title: title, author: "", contentFilename: "")
        let progress = articleID.flatMap { store.mediaProgress(articleID: $0, attachmentKey: attachmentKey) }
        book.onlineChapters = [OnlineChapterRef(index: 0, title: title, url: stream.url.absoluteString)]
        book.audioChapterIndex = 0
        book.audioTimeSeconds = progress?.position ?? 0
        self.book = book
        self.source = .rss(store, articleID: articleID, attachmentKey: attachmentKey, stream)
        self.mediaResources = resources
        self.currentTime = progress?.position ?? 0
        self.lastSavedTime = progress?.position ?? 0
        self.guide = VideoEpisodeGuide(chapters: book.onlineChapters ?? [])
        self.chapterIndex = 0
        player.automaticallyWaitsToMinimizeStalling = true
    }

    var route: VideoEpisodeGuide.Route? { guide.route(containing: chapterIndex) }
    var hasNext: Bool { guide.episode(after: chapterIndex) != nil }
    var hasPrevious: Bool { guide.episode(before: chapterIndex) != nil }

    /// The episode's title as the source names it.
    var episodeTitle: String { title(of: chapterIndex) }

    func title(of chapterIndex: Int) -> String {
        guard let chapters = book.onlineChapters, chapters.indices.contains(chapterIndex) else { return "" }
        return ReaderHTMLUtilities.displayText(fromHTMLFragment: chapters[chapterIndex].title)
    }

    // MARK: Lifecycle

    /// Opens the saved episode at its saved time.
    func start() {
        guard !closed else { return }
        mediaResources?.onStop { [weak self] in Task { @MainActor in self?.resourceAccessRevoked() } }
        guard !guide.isEmpty else {
            phase = .failed(localized("這部影片沒有可播放的集數"))
            return
        }
        AudioSessionActivator.activate(category: .playback, mode: .moviePlayback)
        NowPlayingHub.shared.yieldToVideo()
        observePlayer()
        let resumesSaved = chapterIndex == book.audioChapterIndex
        play(chapterIndex: chapterIndex, at: resumesSaved ? book.audioTimeSeconds : 0)
    }

    /// Saves where it is and lets the player go.
    func close() {
        guard !closed else { return }
        saveProgress(force: true)
        closed = true
        mediaResources?.onStop(nil)
        switch source {
        case .link(let stream), .rss(_, _, _, let stream): stream.closeResource()
        case .book: break
        }
        loadTask?.cancel()
        streamKindTask?.cancel()
        streamKindTask = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        timeObserver = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = nil
        statusObservation = nil
        sizeObservation = nil
        timelineObservations = []
        nowPlayingSession = nil
        pictureInPicture = nil
    }

    /// RSS媒体只承诺前台播放：其资源端点不跨后台存活，切后台即停，也不启动画中画。
    var allowsPictureInPicture: Bool {
        if case .rss = source { return false }
        return true
    }

    func enterBackground() {
        guard !allowsPictureInPicture, !closed else { return }
        heldForBackground = true
        saveProgress(force: true)
        player.pause()
        if phase == .playing { phase = .paused }
    }

    /// 回前台只解除限制，不自动续播，由用户点按继续。
    func enterForeground() { heldForBackground = false }

    private func resourceAccessRevoked() {
        guard !closed else { return }
        close()
        phase = .failed(localized("訂閱來源或登入狀態已變更，請重新開啟"))
    }

    /// Lets the picture go on in Picture in Picture when the app leaves the foreground while it
    /// plays. Only then: the player lives as long as its screen, so a window started from a
    /// button would end with the screen it floats over.
    func attachPictureInPicture(to layer: AVPlayerLayer) {
        guard allowsPictureInPicture, pictureInPicture == nil, AVPictureInPictureController.isPictureInPictureSupported() else { return }
        guard let controller = AVPictureInPictureController(playerLayer: layer) else {
            AppLogger.info("[Video] Picture in Picture unavailable for this layer", level: .notice)
            return
        }
        controller.canStartPictureInPictureAutomaticallyFromInline = true
        controller.delegate = pictureInPictureDelegate
        pictureInPicture = controller
    }

    // MARK: Episodes

    func play(chapterIndex: Int, at time: Double = 0) {
        guard !closed, guide.route(containing: chapterIndex) != nil else { return }
        guard !closed else { return }
        if chapterIndex != self.chapterIndex { saveProgress(force: true) }
        self.chapterIndex = chapterIndex
        if refetchedChapter != chapterIndex { refetchedChapter = nil }
        load(at: time)
    }

    func playNext() {
        if let next = guide.episode(after: chapterIndex) { play(chapterIndex: next) }
    }

    func playPrevious() {
        if let previous = guide.episode(before: chapterIndex) { play(chapterIndex: previous) }
    }

    private func load(at time: Double) {
        rssSeekRevision &+= 1
        isRSSSeeking = false
        loadTask?.cancel()
        streamKindTask?.cancel()
        streamKindTask = nil
        isStream = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        statusObservation = nil
        sizeObservation = nil
        timelineObservations = []
        pictureSize = nil
        phase = .loading
        currentTime = time
        duration = 0
        seekableRange = nil
        pendingSeek = time
        lastSavedTime = time
        let store: BookStore
        switch source {
        case .rss(let rss, let articleID, let key, let stale) where rssStreamStale && rssRefresh != nil:
            let refresh = rssRefresh
            loadTask = Task { [weak self] in
                do {
                    guard let refresh else { return }
                    let (stream, resources) = try await refresh()
                    guard let self, !Task.isCancelled, !self.closed else { stream.closeResource(); return }
                    // 先解除旧会话的撤销回调再停止，旧会话停止不能被当成凭据撤销。
                    self.mediaResources?.onStop(nil)
                    stale.closeResource()
                    self.mediaResources = resources
                    self.source = .rss(rss, articleID: articleID, attachmentKey: key, stream)
                    self.rssStreamStale = false
                    resources.onStop { [weak self] in Task { @MainActor in self?.resourceAccessRevoked() } }
                    self.begin(stream)
                } catch is CancellationError {
                    return
                } catch {
                    guard let self, !self.closed else { return }
                    AppLogger.info("[Video] RSS media re-resolve failed", level: .error)
                    self.phase = .failed((error as? LocalizedError)?.errorDescription ?? localized("無法播放這一集"))
                }
            }
            return
        case .link(let stream), .rss(_, _, _, let stream):
            begin(stream)
            return
        case .book(let bookStore, _):
            store = bookStore
        }
        let book = book
        let chapterIndex = chapterIndex
        loadTask = Task { [weak self] in
            do {
                let stream = try await VideoChapterLinks.stream(
                    for: book, chapterIndex: chapterIndex, priority: .immediate, store: store
                )
                try Task.checkCancellation()
                self?.begin(stream)
            } catch is CancellationError {
                return
            } catch VideoChapterLinkError.notALink(let preview) {
                guard let self else { return }
                // A chapter cached before the book was known as a video — read in the text
                // reader, whose fetch shows a source's note and lets its script open a player
                // or a page — holds that note, not the episode. It is fetched again once, as
                // the episode being played, the same single retry a link that fails to play
                // gets. Delete with that retry once no copy can hold a chapter cached by a
                // build before 2026-11-01's handover (`LegadoJSBridge.videoEpisodeHandover`).
                if self.refetchedChapter != chapterIndex {
                    self.refetchedChapter = chapterIndex
                    AppLogger.info("[Video] cached episode is not a link; fetching it again", level: .notice)
                    VideoChapterLinks.discardResolvedLink(for: book, chapterIndex: chapterIndex, store: store)
                    self.load(at: time)
                } else {
                    AppLogger.info("[Video] episode is not a link: \(preview)", level: .error)
                    self.phase = .failed(VideoChapterLinkError.notALink(preview: preview).localizedDescription)
                }
            } catch {
                AppLogger.error("[Video] episode link failed", error: error,
                                context: ["book": book.id.uuidString, "chapter": "\(chapterIndex)"])
                self?.phase = .failed(error.localizedDescription)
            }
        }
    }

    private func begin(_ stream: VideoStream) {
        let item = AVPlayerItem(asset: HeaderedMediaAsset.make(url: stream.url, headers: stream.headers))
        item.externalMetadata = nowPlayingMetadata()
        let identity = ObjectIdentifier(item)
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let message = item.error?.localizedDescription
            Task { @MainActor in self?.itemStatusChanged(status, error: message, of: identity) }
        }
        sizeObservation = item.observe(\.presentationSize, options: [.new]) { [weak self] item, _ in
            let size = item.presentationSize
            guard size.width > 0, size.height > 0 else { return }
            Task { @MainActor in
                guard self?.player.currentItem.map(ObjectIdentifier.init) == identity else { return }
                self?.pictureSize = size
            }
        }
        // Both change after `readyToPlay`: an HLS playlist without `#EXT-X-ENDLIST` plays as
        // live, its duration indefinite while its seekable span grows with every reload.
        let timelineChanged: @Sendable (AVPlayerItem) -> Void = { [weak self] item in
            let timeline = VideoTimeline(duration: item.duration.seconds,
                                         seekable: item.seekableTimeRanges.map(\.timeRangeValue))
            Task { @MainActor in self?.timelineChanged(timeline, of: identity) }
        }
        timelineObservations = [
            item.observe(\.duration, options: [.new]) { item, _ in timelineChanged(item) },
            item.observe(\.seekableTimeRanges, options: [.new]) { item, _ in timelineChanged(item) },
        ]
        player.replaceCurrentItem(with: item)

        // 查同一个 asset 的轨道；源常把 HLS 放在无扩展名的地址，不能按链接后缀判断。
        let asset = item.asset
        streamKindTask = Task { [weak self] in
            do {
                let isStream = try await asset.load(.tracks).isEmpty
                try Task.checkCancellation()
                guard let self, !self.closed,
                      self.player.currentItem.map(ObjectIdentifier.init) == identity else { return }
                self.isStream = isStream
                self.applyRate()
            } catch is CancellationError {
                return
            } catch {
                // 播放错误仍由 item 报告；仅无法识别媒体类型时保留安全倍速。
                AppLogger.info("[Video] Could not identify media kind for playback speed", level: .notice)
            }
        }
    }

    private func itemStatusChanged(_ status: AVPlayerItem.Status, error: String?, of item: ObjectIdentifier) {
        // A change can arrive after the next episode has replaced the item it was about.
        guard player.currentItem.map(ObjectIdentifier.init) == item else { return }
        switch status {
        case .readyToPlay:
            guard phase == .loading, let item = player.currentItem else { return }
            apply(VideoTimeline(duration: item.duration.seconds,
                                seekable: item.seekableTimeRanges.map(\.timeRangeValue)))
            let seek = pendingSeek
            pendingSeek = 0
            if seek > 0, duration == 0 || seek < duration - 1 {
                if case .rss = source { self.seek(to: seek) }
                else { player.seek(to: CMTime(seconds: seek, preferredTimescale: 600)) }
            }
            resume()
            activateNowPlaying()
        case .failed:
            if case .rss = source, let message = mediaResources?.restrictionMessage {
                phase = .failed(message)
                return
            }
            // A script's link has nothing to resolve it again from.
            if case .rss = source, rssRefresh != nil, refetchedChapter != chapterIndex {
                refetchedChapter = chapterIndex
                rssStreamStale = true
                AppLogger.info("[Video] RSS media failed to play; resolving it again", level: .notice)
                load(at: currentTime)
            } else if case .book(let store, _) = source, refetchedChapter != chapterIndex {
                refetchedChapter = chapterIndex
                AppLogger.info("[Video] link failed to play; resolving it again", level: .notice)
                VideoChapterLinks.discardResolvedLink(for: book, chapterIndex: chapterIndex, store: store)
                load(at: currentTime)
            } else {
                AppLogger.info("[Video] episode failed to play: \(error ?? "-")", level: .error)
                phase = .failed(error ?? localized("無法播放這一集"))
            }
        default:
            break
        }
    }

    private func timelineChanged(_ timeline: VideoTimeline, of item: ObjectIdentifier) {
        guard player.currentItem.map(ObjectIdentifier.init) == item else { return }
        apply(timeline)
    }

    private func apply(_ timeline: VideoTimeline) {
        duration = timeline.duration
        seekableRange = timeline.seekableRange
    }

    // MARK: Transport

    func togglePlayPause() {
        switch phase {
        case .playing: pause()
        case .paused: resume()
        case .ended: play(chapterIndex: guide.firstEpisode ?? chapterIndex)
        case .failed: retry()
        case .loading: break
        }
    }

    func pause() {
        guard phase == .playing else { return }
        player.pause()
        phase = .paused
        saveProgress(force: true)
    }

    func resume() {
        // 后台期间就绪的条目和锁屏命令都不能重新开始播放。
        if heldForBackground {
            player.pause()
            phase = .paused
            return
        }
        player.defaultRate = playingRate
        player.playImmediately(atRate: effectiveRate)
        phase = .playing
    }

    func retry() {
        refetchedChapter = nil
        // 手动重试本身就是一次重新求值；不再叠加失败后的自动重算。
        if case .rss = source, rssRefresh != nil { rssStreamStale = true; refetchedChapter = chapterIndex }
        load(at: currentTime)
    }

    /// Does nothing while nothing is seekable: a live stream with no window, or one still loading.
    func seek(to seconds: Double) {
        guard let range = seekableRange else { return }
        let target = min(max(seconds, range.lowerBound), range.upperBound)
        currentTime = target
        if case .rss = source {
            rssSeekRevision &+= 1
            let revision = rssSeekRevision
            let item = player.currentItem
            isRSSSeeking = true
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { [weak self, weak item] _ in
                Task { @MainActor [weak self, weak item] in
                    guard let self, !self.closed, revision == self.rssSeekRevision,
                          self.player.currentItem === item else { return }
                    self.isRSSSeeking = false
                }
            }
        } else {
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: .zero, toleranceAfter: .zero) { finished in
                if !finished { AppLogger.info("[Video] seek did not finish", level: .notice) }
            }
        }
    }

    func skip(by seconds: Double) {
        seek(to: currentTime + seconds)
    }

    var offeredRates: [Float] {
        isStream == false ? Self.rates : Self.rates.filter { $0 <= Self.streamRateLimit }
    }

    var playingRate: Float { playableRate(rate) }
    var effectiveRate: Float { playableRate(isLongPressing ? Self.longPressRate : rate) }

    private func playableRate(_ rate: Float) -> Float {
        isStream == false ? rate : min(rate, Self.streamRateLimit)
    }

    func setRate(_ rate: Float) {
        self.rate = rate
        applyRate()
    }

    /// 长按只临时改变速度，松开回到用户选定的速度。
    func setLongPressing(_ pressing: Bool) {
        guard pressing != isLongPressing else { return }
        isLongPressing = pressing
        applyRate()
    }

    private func applyRate() {
        player.defaultRate = playingRate
        if phase == .playing { player.rate = effectiveRate }
    }

    // MARK: Observation

    private func observePlayer() {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 1, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            MainActor.assumeIsolated { self?.timeAdvanced(time.seconds) }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let item = notification.object as? AVPlayerItem
            MainActor.assumeIsolated {
                guard let self, item != nil, item === self.player.currentItem else { return }
                self.episodeEnded()
            }
        }
    }

    private func timeAdvanced(_ seconds: Double) {
        guard seconds.isFinite, phase == .playing, !isRSSSeeking else { return }
        currentTime = seconds
        if abs(seconds - lastSavedTime) >= 5 { saveProgress(force: false) }
    }

    private func episodeEnded() {
        if let next = guide.episode(after: chapterIndex) {
            play(chapterIndex: next)
        } else {
            phase = .ended
            currentTime = 0
            saveProgress(force: true)
        }
    }

    // MARK: Progress

    func saveProgress(force: Bool) {
        // UI每秒采样；RSS强制保存必须在暂停/关闭前读取真实时钟，不能丢掉两个采样之间的进度。
        // seek完成前保留用户目标；未就绪/已结束时保留恢复目标/结束归零语义。
        // 书源和脚本链接的保存路径不变，旧seek回调也不能清除新加载的状态。
        if force, case .rss = source, !isRSSSeeking, phase == .playing || phase == .paused,
           player.currentItem?.status == .readyToPlay {
            let position = player.currentTime().seconds
            if position.isFinite, position >= 0, position != currentTime { currentTime = position }
        }
        lastSavedTime = currentTime
        book.audioChapterIndex = chapterIndex
        book.audioTimeSeconds = currentTime
        switch source {
        case .link(let stream):
            VideoLinkPositions.save(currentTime, for: stream.url)
            return
        case .rss(let store, let articleID, let attachmentKey, _):
            if let articleID {
                store.updateMediaProgress(articleID: articleID, attachmentKey: attachmentKey, position: currentTime,
                                          duration: duration > 0 ? duration : nil, force: force)
            }
            return
        case .book(_, persists: false):
            return
        case .book(let store, persists: true):
            store.updateAudioPosition(
                bookId: book.id, chapter: chapterIndex, time: currentTime,
                totalChapters: book.onlineChapters?.count ?? 0, forceSave: force
            )
        }
    }

    // MARK: Now Playing

    /// The lock screen and Control Center through the player's own session, so the audiobook
    /// player's handlers on the shared command center are left as they are.
    private func activateNowPlaying() {
        if nowPlayingSession == nil {
            let session = MPNowPlayingSession(players: [player])
            session.automaticallyPublishesNowPlayingInfo = true
            let commands = session.remoteCommandCenter
            commands.playCommand.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in self?.resume() }
                return .success
            }
            commands.pauseCommand.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in self?.pause() }
                return .success
            }
            commands.togglePlayPauseCommand.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in self?.togglePlayPause() }
                return .success
            }
            commands.nextTrackCommand.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in self?.playNext() }
                return .success
            }
            commands.previousTrackCommand.addTarget { @Sendable [weak self] _ in
                Task { @MainActor in self?.playPrevious() }
                return .success
            }
            commands.changePlaybackPositionCommand.addTarget { @Sendable [weak self] event in
                guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                let position = event.positionTime
                Task { @MainActor in self?.seek(to: position) }
                return .success
            }
            nowPlayingSession = session
        }
        nowPlayingSession?.remoteCommandCenter.nextTrackCommand.isEnabled = hasNext
        nowPlayingSession?.remoteCommandCenter.previousTrackCommand.isEnabled = hasPrevious
        nowPlayingSession?.becomeActiveIfPossible { _ in }
    }

    private func nowPlayingMetadata() -> [AVMetadataItem] {
        let title = AVMutableMetadataItem()
        title.identifier = .commonIdentifierTitle
        title.value = episodeTitle as NSString
        title.extendedLanguageTag = "und"
        let album = AVMutableMetadataItem()
        album.identifier = .commonIdentifierAlbumName
        album.value = book.title as NSString
        album.extendedLanguageTag = "und"
        return [title, album]
    }
}

/// How far an episode reaches and where it can be sought, from what its item reports.
///
/// An MP4 or a finished HLS playlist reports its duration, and is seekable from 0 to there. An
/// HLS playlist without `#EXT-X-ENDLIST` plays as live: its duration is indefinite (NaN), yet its
/// seekable ranges still cover the segments listed so far (measured 2026-11-10 against a 60 s
/// playlist with the tag removed: duration NaN, seekable 0–30 s) — the timeline is those ranges.
/// A live stream with no window to go back in has none, and nothing to seek.
struct VideoTimeline: Equatable, Sendable {
    /// 0 when the item does not know it.
    let duration: Double
    let seekableRange: ClosedRange<Double>?

    init(duration seconds: Double, seekable: [CMTimeRange]) {
        if seconds.isFinite, seconds > 0 {
            duration = seconds
            seekableRange = 0...seconds
            return
        }
        duration = 0
        let spans = seekable.filter { $0.start.isNumeric && $0.end.isNumeric }
        guard let lower = spans.map(\.start.seconds).min(),
              let upper = spans.map(\.end.seconds).max(), upper > lower else {
            seekableRange = nil
            return
        }
        seekableRange = lower...upper
    }
}

/// The interface stays on screen under Picture in Picture, so there is nothing to bring back.
private final class VideoPictureInPictureDelegate: NSObject, AVPictureInPictureControllerDelegate {
    func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        completionHandler(true)
    }
}
