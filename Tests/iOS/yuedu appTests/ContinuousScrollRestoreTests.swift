import CoreText
import YueduCoreText
import Testing
import UIKit
@testable import yuedu_app

@Suite(.serialized)
@MainActor
struct ContinuousScrollRestoreTests {
    enum Source: String, CaseIterable { case txt, markdown, onlineText, onlineHTML }

    private func engine(_ source: Source) -> CoreTextScrollEngine {
        // Short paragraphs deliberately end before the horizontal centre of the
        // viewport. Selection hit-testing is not a reading-position resolver.
        let body = (0..<(source == .markdown ? 900 : 240)).map { "短句\($0)。" }.joined(separator: "\n\n")
        let builder: any AttributedStringBuilding
        switch source {
        case .txt:
            let text = "第1章 起始\n" + body + "\n第2章 繼續\n" + body
            let mapped = TXTMappedTextFile(data: Data(text.utf8), encoding: .utf8)
            builder = TXTLazyAttributedStringBuilder(mappedTextFile: mapped,
                chapterIndexes: TXTChapterParser.parseMappedChapterIndexes(mapped, bookTitle: "Restore"))
        case .markdown:
            builder = MarkdownAttributedStringBuilder(markdown: "# 起始\n\n" + body + "\n\n# 繼續\n\n" + body,
                                                       fallbackTitle: "Restore")
        case .onlineText, .onlineHTML:
            let payloads = (0..<2).map { index in
                ChapterContentPayload(index: index, title: "章節\(index)", plainText: body,
                    body: source == .onlineText ? .plainText(body)
                        : .html(body.components(separatedBy: "\n\n").map { "<p>\($0)</p>" }.joined()),
                    sourceHref: "https://example.invalid/chapter/\(index)")
            }
            builder = OnlineProviderAttributedStringBuilder(provider: RestoreContentProvider(payloads: payloads),
                                                             renderSize: CGSize(width: 390, height: 844))
        }
        return CoreTextScrollEngine(builder: builder, renderSettings: EPUBTestFixtures.renderSettings())
    }

    private func mount(_ engine: CoreTextScrollEngine, position: CoreTextReadingPosition) throws
        -> (UIWindow, CoreTextCollectionScrollViewController, UICollectionView) {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let controller = CoreTextCollectionScrollViewController(engine: engine, axis: .vertical,
            sideInsets: .init(left: 12, right: 12), verticalInset: 20, backgroundColor: .white)
        controller.setInitialPosition(chapter: position.spineIndex, charOffset: position.charOffset)
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let collection = try #require(controller.view.subviews.compactMap { $0 as? UICollectionView }.first)
        collection.layoutIfNeeded()
        return (window, controller, collection)
    }

    @Test("生命周期视口采样不能抢回另一窗口或同步已撤销的写入权", arguments: [false, true])
    func lifecycleSnapshotCannotReclaimRetiredWriter(sync: Bool) async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JSONFileReadingPositionStore(baseURL: folder)
        let key = UUID().uuidString
        let initial = CoreTextReadingPosition(spineIndex: 0, charOffset: 133)
        let engine = engine(.txt)
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        await engine.start(initialChapter: 0, contentWidth: scene.coordinateSpace.bounds.width - 24,
                           loadAdjacentChapters: false)
        let (window, controller, collection) = try mount(engine, position: initial)
        defer { window.isHidden = true; window.rootViewController = nil }
        let stale = try #require(controller.positionForPersistence())
        try #require(stale != initial)
        await store.save(initial, for: key)
        let coordinator = ReaderSessionCoordinator(navigator: ReaderNavigator(
            initialState: ReaderPresentationState(location: ReaderLocation(initial, source: .restored),
                direction: .ltr, spreadMode: .singlePage, viewportSize: CGSize(width: 390, height: 760),
                appearance: ReaderAppearance(theme: .sepia, fontSize: 18, lineHeightMultiple: 1.4,
                    lineSpacing: 2, paragraphSpacing: 6, letterSpacing: 0, marginH: 24, marginV: 28,
                    footerHeight: 20, writingMode: .horizontal), pagingStyle: .slide),
            positionStore: store, bookId: key))
        coordinator.restoreSync()
        #expect(coordinator.state.location.coreTextPosition == initial)
        let navigator = coordinator.navigator
        controller.onScrollMotion = { navigator.noteScrollMotion() }
        #expect(!navigator.captureScrollPositionForLifecycleSave(stale))
        #expect(!(await coordinator.navigator.flush()))
        #expect(store.loadSync(for: key) == initial)
        // 自动阅读尚未停下就进入后台，刷新必须采用实际滚动后的坐标。
        controller.autoScroll(by: 210)
        let moved = try #require(controller.positionForPersistence())
        try #require(moved != stale && moved != initial)
        #expect(navigator.captureScrollPositionForLifecycleSave(moved))
        #expect(await navigator.flush())
        #expect(store.loadSync(for: key) == moved)
        // 下一次移动后别处先更新了文件，覆盖回调到来时不能再次抢写。
        controller.autoScroll(by: 180)
        let pending = try #require(controller.positionForPersistence())
        try #require(pending != moved)
        let remote = CoreTextReadingPosition(spineIndex: 1, charOffset: 888)
        let other = JSONFileReadingPositionStore(baseURL: folder)
        if sync {
            #expect(other.applySyncItems([ReadingPositionSyncItem(bookId: key, position: remote,
                                                                 countsPictures: true)]) == 1)
        } else {
            await other.save(remote, for: key)
        }
        // 同一入口被 ReaderView 的退出、后台与覆盖回调复用，重复回调也不能生成新的阅读意图。
        for _ in 0..<3 {
            let sample = try #require(controller.positionForPersistence())
            #expect(!navigator.captureScrollPositionForLifecycleSave(sample))
            let receipt = await coordinator.navigator.flush()
            #expect(!receipt)
            #expect(store.loadSync(for: key) == remote)
        }
        #expect(controller.positionForPersistence() == pending)
        #expect(!navigator.canPublishPosition)
        controller.autoScroll(by: 160)
        let resumed = try #require(controller.positionForPersistence())
        try #require(resumed != pending)
        #expect(navigator.captureScrollPositionForLifecycleSave(resumed))
        #expect(await navigator.flush())
        #expect(store.loadSync(for: key) == resumed)
        #expect(collection.contentOffset.y.isFinite)
    }

    @Test(arguments: Source.allCases)
    func shortLineProgressSurvivesDiskSaveAndColdReopen(source: Source) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let width = scene.coordinateSpace.bounds.width - 24
        let first = engine(source)
        let spine = source == .markdown ? 1 : 0
        await first.start(initialChapter: spine, contentWidth: width, loadAdjacentChapters: false)
        guard case .legacy(let chunk) = try #require(first.chunks.dropFirst().first) else {
            Issue.record("Expected the attributed-string scroll route"); return
        }
        chunk.materializeFrameIfNeeded()
        let lines = CTFrameGetLines(try #require(chunk.frame)) as! [CTLine]
        let line = try #require(lines.dropFirst(8).first)
        let target = CoreTextReadingPosition(spineIndex: spine, charOffset: CTLineGetStringRange(line).location)
        #expect(target.charOffset > chunk.charRange.location)
        let (window, controller, collection) = try mount(first, position: target)
        defer { window.isHidden = true; window.rootViewController = nil }
        var saved: CoreTextReadingPosition?
        controller.onProgressCommit = { saved = $0 }
        controller.scrollViewDidEndDragging(collection, willDecelerate: false)
        #expect(saved == target, "\(source): a short line must not save the chunk start")

        let bookID = "scroll-restore-test-" + UUID().uuidString
        let path = StorageLocations.readingPosition.appendingPathComponent(bookID + ".json")
        defer { try? FileManager.default.removeItem(at: path) }
        await JSONFileReadingPositionStore().save(try #require(saved), for: bookID)
        window.isHidden = true
        window.rootViewController = nil
        let reopened = try #require(JSONFileReadingPositionStore().loadSync(for: bookID))
        let second = engine(source)
        await second.start(initialChapter: reopened.spineIndex, contentWidth: width, loadAdjacentChapters: false)
        let (nextWindow, nextController, nextCollection) = try mount(second, position: reopened)
        defer { nextWindow.isHidden = true; nextWindow.rootViewController = nil }
        var resaved: CoreTextReadingPosition?
        nextController.onProgressCommit = { resaved = $0 }
        nextController.scrollViewDidEndDragging(nextCollection, willDecelerate: false)
        #expect(resaved == target, "\(source): rebuilding the engine and viewport must preserve the saved line")
    }

    /// FB-159: at 80–120 s/頁 one frame of 自動閱讀 is a fraction of a pixel. The scroll view
    /// rounds that away, and reading "the offset did not grow" as "the content ended" quit the
    /// mode on its second frame — every time it was entered again, at the speed it had saved.
    @Test("自動閱讀 at its slowest speed accumulates sub-pixel frames instead of ending (FB-159)")
    func slowAutoReadAccumulatesSubPixelFrames() async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let engine = engine(.txt)
        await engine.start(initialChapter: 0, contentWidth: scene.coordinateSpace.bounds.width - 24,
                           loadAdjacentChapters: false)
        let (window, controller, collection) = try mount(engine, position: .chapterStart(0))
        defer { window.isHidden = true; window.rootViewController = nil }
        let pixel = 1 / window.screen.scale
        // 120 s for one page at 120 Hz: AutoReadController's per-frame fraction times the viewport.
        let fraction = AutoReadController.fraction(ofPageIn: 1.0 / 120, secondsPerPage: 120)
        let step = controller.autoScrollViewportHeight * CGFloat(fraction)
        #expect(step < pixel / 2, "the case under test is a frame smaller than half a pixel")
        let start = collection.contentOffset.y
        let frames = 600
        var stoppedAt: Int?
        for frame in 0..<frames {
            if !controller.autoScroll(by: step) { stoppedAt = frame; break }
        }
        #expect(stoppedAt == nil, "mid-chapter, 自動閱讀 ended at frame \(stoppedAt ?? -1)")
        let moved = collection.contentOffset.y - start
        #expect(abs(moved - step * CGFloat(frames)) <= pixel + 0.001,
                "\(frames) frames of \(step)pt moved \(moved)pt")
    }

    @Test(arguments: Source.allCases)
    func restoreIncludesChapterLeadingSpacing(source: Source) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let engine = engine(source)
        let width = scene.coordinateSpace.bounds.width - 24
        await engine.start(initialChapter: 0, contentWidth: width, loadAdjacentChapters: false)
        await engine.start(initialChapter: 1, contentWidth: width, loadAdjacentChapters: false)
        let row = try #require(engine.chapterRanges[1]?.lowerBound)
        guard case .legacy(let chunk) = engine.chunks[row] else { Issue.record("Expected CoreText"); return }
        chunk.materializeFrameIfNeeded()
        let lines = CTFrameGetLines(try #require(chunk.frame)) as! [CTLine]
        let offset = CTLineGetStringRange(try #require(lines.dropFirst(8).first)).location
        let (window, _, collection) = try mount(engine, position: .init(spineIndex: 1, charOffset: offset))
        defer { window.isHidden = true; window.rootViewController = nil }
        let cell = try #require(collection.cellForItem(at: IndexPath(item: row, section: 0)) as? CoreTextChunkCollectionCell)
        let lineY = try #require(chunk.topOffset(forCharacterIndex: offset))
        let actual = cell.drawView.convert(CGPoint(x: 0, y: lineY), to: collection).y
        let requested = collection.contentOffset.y + collection.adjustedContentInset.top
        #expect(abs(actual - requested) <= 1 / window.screen.scale + 0.001,
                "\(source): restored line displaced by \(actual - requested)pt at a chapter boundary")
    }

    @Test(arguments: Source.allCases)
    func previousChapterArrivalPreservesTheLiveLineAndExitSnapshot(source: Source) async throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let engine = engine(source)
        let width = scene.coordinateSpace.bounds.width - 24
        await engine.start(initialChapter: 1, contentWidth: width, loadAdjacentChapters: false)
        let (window, controller, collection) = try mount(engine, position: .chapterStart(1))
        defer { window.isHidden = true; window.rootViewController = nil }
        // Move without a scroll-end callback: the held checkpoint is still the
        // opening position when the previous chapter completes.
        collection.setContentOffset(CGPoint(x: 0, y: 431.25), animated: false)
        collection.layoutIfNeeded()
        let position = try #require(controller.positionForPersistence())
        #expect(position.spineIndex == 1)
        #expect(position.charOffset > 0)
        func lineScreenY() throws -> CGFloat {
            let row = try #require(engine.chunkIndex(forChapter: 1, charOffset: position.charOffset))
            let cell = try #require(collection.cellForItem(at: IndexPath(item: row, section: 0)) as? CoreTextChunkCollectionCell)
            let y = try #require(cell.currentChunk?.topOffset(forCharacterIndex: position.charOffset))
            return cell.drawView.convert(CGPoint(x: 0, y: y), to: window).y
        }
        let before = try lineScreenY()
        let retainedViews = collection.visibleCells.compactMap { ($0 as? CoreTextChunkCollectionCell)?.drawView }
        for view in retainedViews { view.layer.displayIfNeeded() }
        let drawCounts = retainedViews.map(\.drawCount)
        await engine.start(initialChapter: 0, contentWidth: width, loadAdjacentChapters: false)
        collection.layoutIfNeeded()
        #expect(abs(try lineScreenY() - before) <= 1 / window.screen.scale + 0.001)
        #expect(controller.positionForPersistence() == position)
        #expect(controller.viewportCommitDiagnostics.insertions > 0)
        #expect(controller.viewportCommitDiagnostics.maximumScreenError <= 1 / window.screen.scale + 0.001)
        for (view, count) in zip(retainedViews, drawCounts) where view.window != nil {
            view.layer.displayIfNeeded()
            #expect(view.drawCount == count, "changing chapter spacing must not redraw unchanged text")
        }
    }
}

private struct RestoreContentProvider: BookContentProvider {
    let payloads: [ChapterContentPayload]
    var totalChapters: Int { payloads.count }
    func chapterTitle(at index: Int) -> String { payloads[index].title }
    func contentForChapter(index: Int) async throws -> ChapterContentPayload { payloads[index] }
}
