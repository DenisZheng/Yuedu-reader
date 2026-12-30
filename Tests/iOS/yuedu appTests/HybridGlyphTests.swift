import CoreText
import Foundation
import Testing
import UIKit
@testable import YueduCoreText

@MainActor
struct HybridGlyphTests {
    private struct Line {
        let glyphs: [CGGlyph]
        let fonts: Set<String>
        let width: CGFloat
    }

    nonisolated private static let characters = [
        "𠮷", "\u{1F600}", "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}", "\u{845B}\u{E0100}",
        "か\u{309A}", "e\u{301}", "\u{FF76}\u{FF9E}",
    ]

    @Test("两端对齐不拆开 UTF-16 多单元字符", arguments: characters, [false, true])
    func justifiedLinePreservesShapedGlyphs(character: String, vertical: Bool) async throws {
        let body = String(repeating: "永\(character)字", count: 60)
        let plain = try await lines(body, alignment: "left", vertical: vertical)
        let justified = try await lines(body, alignment: "justify", vertical: vertical)
        try #require(plain.count > 2 && plain.count == justified.count)
        for (index, pair) in zip(plain, justified).enumerated() {
            #expect(pair.0.glyphs == pair.1.glyphs, "第 \(index) 行字形发生变化")
            #expect(pair.0.fonts == pair.1.fonts, "第 \(index) 行字体发生变化")
        }
        let measure: CGFloat = vertical ? 760 : 350
        for line in justified.dropLast() {
            #expect(abs(line.width - measure) < 0.1)
        }
    }

    private func lines(_ body: String, alignment: String, vertical: Bool) async throws -> [Line] {
        let size = vertical ? CGSize(width: 3000, height: 776) : CGSize(width: 366, height: 20000)
        var config = BrowserLayoutConfig(renderWidth: size.width, renderHeight: size.height,
                                         rootFontSize: 17, fontFamilies: ["PingFangSC-Regular"],
                                         textColor: .black, backgroundColor: .white)
        config.writingMode = vertical ? .verticalRTL : .horizontal
        let css = "html{font-size:17px;line-height:1.5;text-align:justify;font-family:'PingFang SC'} p{text-align:\(alignment);margin:0;}"
        let doc = BrowserLayoutDocument(html: "<html lang='zh-Hant'><body><p>\(body)</p></body></html>",
                                        cssTexts: [css], config: config)
        let pages = try await doc.renderPages(containerSize: size)
        var seen: [CTLine] = []
        for fragment in BrowserLayoutTestSupport.allTextFragments(pages) {
            if let line = fragment.ctLine, !seen.contains(where: { $0 === line }) { seen.append(line) }
        }
        return seen.map { line in
            var glyphs: [CGGlyph] = []
            var fonts = Set<String>()
            for run in CTLineGetGlyphRuns(line) as! [CTRun] {
                var own = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
                CTRunGetGlyphs(run, CFRange(location: 0, length: 0), &own)
                glyphs.append(contentsOf: own)
                let font = (CTRunGetAttributes(run) as NSDictionary)[kCTFontAttributeName] as! CTFont
                fonts.insert(CTFontCopyPostScriptName(font) as String)
            }
            let width = CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)
                - CTLineGetTrailingWhitespaceWidth(line))
            return Line(glyphs: glyphs, fonts: fonts, width: width)
        }
    }
}
