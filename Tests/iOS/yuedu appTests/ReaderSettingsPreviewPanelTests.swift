import Testing
import UIKit
import YueduCoreText
@testable import yuedu_app

@MainActor
struct ReaderSettingsPreviewPanelTests {
    @Test("设置预览按实际正文字号、段距、边距和书写方向排版", arguments: [12, 32])
    func preview(size: Int) async throws {
        let mode: ReaderWritingMode = size == 12 ? .horizontal : .verticalRTL
        let settings = ReaderRenderSettings(
            theme: "preview", textColor: .red, backgroundColor: .white, fontSize: CGFloat(size),
            lineHeightMultiple: 1.5, lineSpacing: CGFloat(size) / 2, paragraphSpacing: 11,
            letterSpacing: 1, marginH: 20, marginV: 16, footerHeight: 0, contentInsets: .zero,
            writingMode: mode)
        let text = "山中一夜雨。\n树杪百重泉。"
        let panel = ReaderSettingsPreviewPanel(settings: settings, marginH: 20, text: text)
        let result = await panel.firstPage(size: CGSize(width: 342, height: 220))
        let page = try #require(result)
        #expect(page.writingMode == mode)
        #expect(page.contentInsets.left == 20)
        #expect(page.pageRanges.first?.length ?? 0 > 0)
        let attributes = page.attributedString.attributes(at: 0, effectiveRange: nil)
        #expect((attributes[.font] as? UIFont)?.pointSize == CGFloat(size))
        #expect((attributes[.paragraphStyle] as? NSParagraphStyle)?.paragraphSpacing == 11)
        #expect(page.attributedString.string.contains("山中一夜雨"))
    }
}
