import Testing
import UIKit
@testable import YueduCoreText
@testable import yuedu_app

@MainActor
struct HybridSupplementTests {
    @Test("段间译文实际排在对应原文下，原文字串、段落范围和锚点不漂移")
    func bilingual() async throws {
        let originals = ["First paragraph.", "Next paragraph."]
        let translations = ["第一段。", "下一段。"]
        let html = "<html><body><p>First paragraph.</p><p id='next'>Next paragraph.</p></body></html>"
        var config = BrowserLayoutConfig(renderWidth: 320, renderHeight: 480, rootFontSize: 17)
        func document(_ config: BrowserLayoutConfig) -> HTMLLayoutDocument {
            HTMLLayoutDocument(input: .currentCompatibility(html: html, cssTexts: ["p{margin:0}"]), configuration: config)
        }
        let plain = document(config)
        let reference = try plain.prepareContinuous()
        config.textSupplements = { units in
            units.indices.compactMap { index in
                guard originals.indices.contains(index), units[index].text == originals[index] else { return nil }
                return BrowserTextSupplement(unit: index, text: translations[index], placement: .after, language: "zh-Hans")
            }
        }
        let doc = document(config)
        let session = try doc.makePageSession()
        try await session.finish()
        let continuous = try doc.prepareContinuous()
        let before = reference.makeDocument()
        let after = continuous.makeDocument()
        #expect(after.sourceText == before.sourceText)
        #expect(session.sourceText == before.sourceText)
        #expect(continuous.paragraphRanges == reference.paragraphRanges)
        #expect(after.anchorOffsets == before.anchorOffsets)
        #expect(after.anchorOffsets["next"] == (before.sourceText as NSString).range(of: originals[1]).location)
        #expect(continuous.textUnits.map(\.text) == originals)
        let page = try #require(session.completedPages.first)
        let list = DisplayListBuilder.build(for: page, sourceText: session.sourceText)
        let items = list.items.compactMap { item -> DisplayTextItem? in
            if case .text(let t) = item { return t }; return nil
        }
        let added = items.filter(\.isAddedContent)
        try #require(added.count == 2 && continuous.textUnits.count == 2)
        for i in originals.indices {
            let original = try #require(items.first { $0.text == originals[i] })
            let unit = continuous.textUnits[i]
            #expect(added[i].renderedTextOverride == translations[i])
            #expect(added[i].sourceRange == NSRange(location: NSMaxRange(unit.sourceRange), length: 0))
            #expect(added[i].rect.minY >= original.rect.maxY - 0.5)
            if i > 0 { #expect(original.rect.minY >= added[i - 1].rect.maxY - 0.5) }
        }
    }
}
