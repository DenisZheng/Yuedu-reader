import Combine
import SwiftUI
import Testing
import UIKit
import XCTest
@testable import yuedu_app

@Suite("漫画跳页与换书加载", .serialized)
@MainActor
struct FixedPageImageSchedulingTests {
    @Test("漫画进度条松手时只跳一次，取消不跳，辅助功能按单页调整")
    func sliderCommitsOnlyOnRelease() async throws {
        let state = FixedPageReaderState()
        state.totalPages = 240
        var jumps = [Int]()
        state.onJumpToPage = { [weak state] index in
            jumps.append(index)
            state?.currentPage = index
        }
        let controls = NavigationStack {
            FixedPageReaderControlsOverlay(state: state, onClose: {}, onOpenTouchZoneEditor: {})
        }
        try await withAccessibleSlider(in: controls) { slider, host in
            #expect(slider.accessibilityLabel == localized("閱讀進度"))
            #expect(slider.effectiveUserInterfaceLayoutDirection == .rightToLeft)
            slider.sendActions(for: .touchDown)
            slider.setFraction(40.0 / 239)
            slider.sendActions(for: .valueChanged)
            slider.sendActions(for: .touchCancel)
            #expect(jumps.isEmpty)
            slider.sendActions(for: .touchDown)
            slider.setFraction(89.0 / 239)
            slider.sendActions(for: .touchUpInside)
            #expect(jumps == [89])
            #expect(await eventually(host) { abs(slider.fraction - 89.0 / 239) < 0.0001 })
            slider.accessibilityIncrement()
            #expect(jumps == [89, 90])
            slider.accessibilityDecrement()
            #expect(jumps == [89, 90, 89])
        }
    }

    @Test("240 页章节顺读、连续跳到第 90 和 121 页，再打开同站另一本书")
    func jumpAndReopen() async throws {
        let png = Self.png()
        let pending = XCTestExpectation(description: "退出前已经有未完成的可见页请求")
        let server = try LoopbackPageServer { path in
            if path == "/a/140.png" { pending.fulfill() }
            // 中间页和预取页故意不响应；可读页无需等待它们的网络超时。
            switch path {
            case "/a/0.png", "/a/1.png", "/a/89.png", "/a/120.png", "/b/0.png":
                return .body(png, type: "image/png", after: .seconds(0))
            default: return .never
            }
        }
        let base = try await server.start()
        defer { server.stop() }
        let directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { do { try FileManager.default.removeItem(at: directory) } catch { Issue.record(error) } }
        let store = BookStore(metadataFileURL: directory.appendingPathComponent("books.json"))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        defer { window.isHidden = true; window.rootViewController = nil }

        func open(_ name: String) async throws -> FixedPageReaderState {
            var book = ReadingBook(title: name, author: "", contentFilename: "")
            book.isOnline = true
            book.contentPipelineKind = .manga
            store.readerSettings.setFixedPageConfiguration(.recommendedDefault(for: .rtl), for: book.id)
            let url = base.appendingPathComponent(name).absoluteString
            book.onlineChapters = [OnlineChapterRef(index: 0, title: name, url: url)]
            let fetcher = MockChapterFetcher()
            let content = (0..<240).map { "<img src=\"\(url)/\($0).png\">" }.joined(separator: "\n")
            await fetcher.enqueuePackage(chapterIndex: 0, package: ChapterPackage(
                bookId: book.id, chapterIndex: 0, sourceURL: nil, tocTitle: nil, canonicalTitle: nil,
                content: content, contentChecksum: "", rawHTMLFilename: nil, normalizedHTMLFilename: nil,
                savedAt: Date(), state: .cached, failureReason: nil))
            let state = FixedPageReaderState()
            let ready = XCTestExpectation(description: "整章页码可用")
            let observation = state.$totalPages.first { $0 == 240 }.sink { _ in ready.fulfill() }
            defer { observation.cancel() }
            window.rootViewController = FixedPageReaderViewController(
                book: book, store: store, state: state, chapterFetcher: fetcher)
            window.makeKeyAndVisible()
            try #require(await XCTWaiter.fulfillment(of: [ready], timeout: 5) == .completed)
            return state
        }

        func displayed(_ index: Int) async throws -> Bool {
            let reader = try #require(window.rootViewController as? FixedPageReaderViewController)
            let pager = try #require(reader.reader?.children.first as? UIPageViewController)
            let spread = try #require(pager.viewControllers?.first as? FixedPageSpreadViewController)
            let page = try #require(spread.pageControllers.first { $0.pageIndex == index })
            if page.imageView.image == nil {
                let shown = XCTNSPredicateExpectation(predicate: NSPredicate(format: "image != nil"), object: page.imageView)
                _ = await XCTWaiter.fulfillment(of: [shown], timeout: 3)
            }
            return page.imageView.image != nil && page.imageView.window === window
        }

        let first = try await open("a")
        try #require(try await displayed(0))
        first.onJumpToPage?(1)
        try #require(try await displayed(1))
        for index in stride(from: 10, through: 80, by: 10) {
            first.onJumpToPage?(index)
            await Task.yield()
        }
        first.onJumpToPage?(89)
        #expect(try await displayed(89), "第 90 页请求数：\(server.requests(startingWith: "/a/89.png"))")
        first.onJumpToPage?(120)
        #expect(try await displayed(120), "第 121 页请求数：\(server.requests(startingWith: "/a/120.png"))")
        #expect(server.requests(startingWith: "/a/89.png") == 1)
        #expect(server.requests(startingWith: "/a/120.png") == 1)
        first.onJumpToPage?(140)
        try #require(await XCTWaiter.fulfillment(of: [pending], timeout: 3) == .completed)
        window.rootViewController = nil
        _ = try await open("b")
        #expect(try await displayed(0), "换书首图请求数：\(server.requests(startingWith: "/b/0.png"))")
        #expect(server.requests(startingWith: "/b/0.png") == 1)
    }

    @Test("并发请求需要规则解码的漫画页时，原图下载仍能启动并全部还原")
    func concurrentDecodedPages() async throws {
        let bytes = Data(Self.png().reversed())
        let server = try LoopbackPageServer { _ in .body(bytes, type: "image/png", after: .seconds(0)) }
        let base = try await server.start()
        defer { server.stop() }
        var source = BookSource(bookSourceUrl: base.absoluteString, bookSourceName: "合成漫画")
        source.ruleContent.imageDecode = "@js:result.reverse()"
        let decoder = try #require(FixedPageImageDecoder(source: source))
        let done = XCTestExpectation(description: "所有漫画页下载和解码完成")
        done.expectedFulfillmentCount = 12
        let jobs = (0..<12).map { index in
            let page = FixedPage(id: index, imageURL: base.appendingPathComponent("\(index).png").absoluteString,
                                 headers: [:], imageDecoder: decoder)
            return Task {
                let image = await FixedPageImageLoader.loadImage(for: page, targetWidth: 0, renderScale: 1)
                if !Task.isCancelled {
                    #expect(image?.cgImage?.width == 12)
                    done.fulfill()
                }
            }
        }
        defer { jobs.forEach { $0.cancel() } }
        let result = await XCTWaiter.fulfillment(of: [done], timeout: 5)
        #expect(result == .completed, "实际发出的原图请求数：\(server.requests(startingWith: "/"))")
        #expect(server.requests(startingWith: "/") == jobs.count)
    }

    @Test("取消待解码图片时原图请求也退出，后续页面能继续发出请求")
    func cancellingDecodedPagesReleasesDownloads() async throws {
        let started = (0..<8).map { XCTestExpectation(description: "第 \($0) 张原图开始请求") }
        let server = try LoopbackPageServer { path in
            if let index = Int(path.dropFirst()), started.indices.contains(index) { started[index].fulfill() }
            return .never
        }
        let base = try await server.start()
        defer { server.stop() }
        var source = BookSource(bookSourceUrl: base.absoluteString, bookSourceName: "合成漫画")
        source.ruleContent.imageDecode = "@js:result.reverse()"
        let decoder = try #require(FixedPageImageDecoder(source: source))
        for (index, request) in started.enumerated() {
            let page = FixedPage(id: index, imageURL: base.appendingPathComponent(String(index)).absoluteString,
                                 headers: [:], imageDecoder: decoder)
            let job = Task { await FixedPageImageLoader.loadImage(for: page, targetWidth: 0, renderScale: 1) }
            let result = await XCTWaiter.fulfillment(of: [request], timeout: 3)
            job.cancel()
            #expect(await job.value == nil)
            try #require(result == .completed, "取消前面的载入后，第 \(index + 1) 张原图仍未发出请求")
        }
    }

    private static func png() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let bounds = CGRect(x: 0, y: 0, width: 12, height: 24)
        return UIGraphicsImageRenderer(bounds: bounds, format: format).pngData { context in
            UIColor.blue.setFill()
            context.fill(bounds)
        }
    }
}
