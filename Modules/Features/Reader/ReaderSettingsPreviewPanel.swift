import SwiftUI
import UIKit

/// 用阅读器的 TXT 正文、分页和绘制路径显示样文，字号不再限制在 17 到 24 点。
struct ReaderSettingsPreviewPanel: View {
    let settings: ReaderRenderSettings
    let marginH: CGFloat
    var text = localized("ReaderSettings.Preview.Sample")

    @State private var layout: CoreTextPaginator.ChapterLayout?
    private struct Key: Equatable {
        let settings: ReaderRenderSettings
        let size: CGSize
        let margin: CGFloat
        let text: String
    }

    var body: some View {
        GeometryReader { proxy in
            Color(uiColor: settings.backgroundColor)
                .overlay {
                    if let layout {
                        PreviewPage(layout: layout)
                            .allowsHitTesting(false)
                    }
                }
                .task(id: Key(settings: settings, size: proxy.size, margin: marginH, text: text)) {
                    let page = await firstPage(size: proxy.size)
                    guard !Task.isCancelled else { return }
                    layout = page
                }
        }
        .frame(height: 220)
        .clipped()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityAddTraits(.isStaticText)
    }

    func firstPage(size: CGSize) async -> CoreTextPaginator.ChapterLayout? {
        guard size.width > 0, size.height > 48 else { return nil }
        let margin = min(marginH, max(0, (size.width - settings.fontSize * 4) / 2))
        let body = await TXTLazyAttributedStringBuilder.typeset(
            text, title: "", settings: settings, themeTextColor: settings.textColor,
            themeBackgroundColor: settings.backgroundColor, columnWidth: size.width - 2 * margin,
            parsesAozoraMarkup: false)
        guard !Task.isCancelled else { return nil }
        let request = PaginationRequest(
            spineIndex: 0, attributedString: body.attributedString, imagePage: nil,
            pageBackgroundImage: nil, pageBackgroundColor: nil, darkPageBackgroundColor: nil,
            anchorOffsets: [:], renderSize: size, fontSize: settings.fontSize,
            paragraphSpacing: settings.paragraphSpacing, letterSpacing: settings.letterSpacing,
            contentInsets: UIEdgeInsets(top: 26, left: margin, bottom: 22, right: margin),
            revision: body.revision, writingMode: settings.writingMode)
        guard let page = await PaginationManager().paginateFirstPage(request)?.layout,
              !page.pageRanges.isEmpty, !Task.isCancelled else { return nil }
        return page.withUpdatedAppearance(
            textColor: settings.textColor, backgroundColor: settings.backgroundColor,
            readerBackgroundImage: nil, regexHighlightConfiguration: settings.regexHighlightConfiguration,
            readerStyleAppearance: settings.readerStyleAppearance,
            readerStyleAssetRevision: settings.readerStyleAssetRevision)
    }

    private struct PreviewPage: UIViewRepresentable {
        let layout: CoreTextPaginator.ChapterLayout

        func makeUIView(context: Context) -> CoreTextPageView { CoreTextPageView(frame: .zero) }

        func updateUIView(_ view: CoreTextPageView, context: Context) {
            view.configure(layout: layout, pageIndex: 0)
        }
    }
}

#Preview("正文预览") {
    ReaderSettingsPreviewPanel(settings: ReaderRenderSettings(
        theme: "preview", textColor: .label, backgroundColor: .secondarySystemBackground,
        fontSize: 18, lineHeightMultiple: 1.65, lineSpacing: 11.7, paragraphSpacing: 14.4,
        letterSpacing: 0, marginH: 24, marginV: 16, footerHeight: 0, contentInsets: .zero), marginH: 24)
}
