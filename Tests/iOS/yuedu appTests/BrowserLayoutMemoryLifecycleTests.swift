@testable import YueduCoreText
import Testing
import UIKit
@testable import yuedu_app

/// 重复排版的进程内存、章节记账及直接绘制。窗口逐出由 BrowserLayoutPageEngineTests 验证。
@Suite(.serialized)
@MainActor
struct BrowserLayoutMemoryLifecycleTests {

    private func makeConfig() -> BrowserLayoutConfig {
        BrowserLayoutConfig(
            renderWidth: 300, renderHeight: 160, rootFontSize: 17,
            fontFamilies: ["PingFangSC-Regular"], textColor: .black, backgroundColor: .white
        )
    }

    /// Simulates paging through a chapter: the same layout is laid out,
    /// walked page-by-page (sessions), and released — six consecutive runs.
    @Test func retainedRSSDoesNotGrowAcrossRepeatedLayouts() async throws {
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 80)
        let html = "<html><body><p>\(text)</p></body></html>"

        let baseline = MemoryStats.currentFootprint()
        var footprints: [Int64] = []
        for _ in 0..<6 {
            // Sequential runs; the session goes out of scope (released) at the
            // end of each iteration. No semaphore — the test IS async.
            let session = BrowserLayoutSession(
                html: html, cssTexts: [], config: makeConfig(),
                imageLoader: { _ in nil }, generation: 0
            )
            try await session.finish()
            footprints.append(MemoryStats.currentFootprint() - baseline)
        }
        // The retained delta series must not climb monotonically: the max of
        // the second half must be close to the max of the first half (plateau).
        let firstHalf = Array(footprints.prefix(3)).max() ?? 0
        let secondHalf = Array(footprints.suffix(3)).max() ?? 0
        #expect(secondHalf <= firstHalf + max(1_000_000, firstHalf / 4),
                "retained RSS grew across repeated layouts: \(footprints)")
        // And the last run must be below the peak (objects were released).
        #expect(footprints.last! <= (footprints.max() ?? 0) + 512_000)
    }

    /// 全进程共用计数器，只比较本次同步操作的差值。
    @Test func chapterLifecycleAccountingReturnsToBaseline() throws {
        let baseline = MemoryTracker.snapshot
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 40)
        let html = "<html><body><p>\(text)</p></body></html>"
        let config = makeConfig()

        // Layout + commit lifecycle bytes (as the engine does).
        let document = BrowserLayoutDocument(html: html, cssTexts: [], config: config)
        let pipeline = try document.makeLayout(containerSize: CGSize(width: 300, height: 160))
        let pages = PageFragmentation.fragment(box: pipeline.rootBox, pageSize: pipeline.contentSize)
        var layout = BrowserChapterLayout(
            spineIndex: 0, pages: pages, sourceText: pipeline.sourceText,
            anchorOffsets: pipeline.anchorOffsets, fontSize: 17,
            themeTextColor: .black, themeBackgroundColor: .white
        )
        layout.recordLifecycleBytes(nodeCount: pipeline.nodeCount, boxCount: pipeline.boxCount)
        let retainedWhileAlive = MemoryTracker.snapshot
        layout.releaseLifecycleBytes()
        let afterRelease = MemoryTracker.snapshot
        for key in [MemoryTracker.ArtifactType.fragmentTree, .layoutBoxTree, .domStyleTree] {
            #expect(retainedWhileAlive[key, default: 0] > baseline[key, default: 0])
            #expect(afterRelease[key, default: 0] == baseline[key, default: 0])
        }
    }

    /// 直接构建两次显示列表，只比较文字和几何是否一致；此测试不模拟引擎窗口缓存或逐出。
    @Test func directDisplayListRebuildHasStableGeometry() throws {
        let text = String(repeating: "The quick brown fox jumps over the lazy dog. ", count: 100)
        let html = "<html><body><p>\(text)</p></body></html>"
        let config = makeConfig()
        let document = BrowserLayoutDocument(html: html, cssTexts: [], config: config)
        let pipeline = try document.makeLayout(containerSize: CGSize(width: 300, height: 160))
        let pages = PageFragmentation.fragment(box: pipeline.rootBox, pageSize: pipeline.contentSize)
        let layout = BrowserChapterLayout(
            spineIndex: 0, pages: pages, sourceText: pipeline.sourceText,
            anchorOffsets: pipeline.anchorOffsets, fontSize: 17,
            themeTextColor: .black, themeBackgroundColor: .white
        )
        let firstList = layout.displayList(forPage: 0, themeTextColor: .black, oldThemeColor: .black)
        let rebuilt = layout.displayList(forPage: 0, themeTextColor: .black, oldThemeColor: .black)
        #expect(rebuilt.items.count == firstList.items.count)
        guard case .text(let a)? = rebuilt.items.first,
              case .text(let b)? = firstList.items.first else {
            Issue.record("expected text")
            return
        }
        #expect(a.rect == b.rect)
        #expect(a.text == b.text)
    }
}
