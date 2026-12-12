import SwiftUI

/// 临时隐私模式开启时的轻量状态提示条，供搜索与订阅页复用。
struct PrivacyModeBanner: View {
    let onTurnOff: () -> Void

    var body: some View {
        HStack(spacing: DSSpacing.sm) {
            Image(systemName: "eye.slash.fill")
                .font(DSFont.footnote)
                .foregroundStyle(DSColor.accent)
                .accessibilityHidden(true)
            Text(localized("隱私模式已開啟"))
                .font(DSFont.footnote.weight(.medium))
                .foregroundStyle(DSColor.textPrimary)
                .lineLimit(1)
            Spacer(minLength: DSSpacing.sm)
            Button(localized("退出隱私模式"), action: onTurnOff)
                .font(DSFont.footnote.weight(.semibold))
                .buttonStyle(.borderless)
                .accessibilityIdentifier("privacy.mode.exit")
        }
        .padding(.horizontal, DSSpacing.lg)
        .padding(.vertical, DSSpacing.sm)
        .background(DSColor.surface, in: RoundedRectangle(cornerRadius: DSRadius.md))
        .padding(.horizontal, DSSpacing.lg)
        .padding(.vertical, DSSpacing.xs)
        .accessibilityElement(children: .contain)
    }
}

#Preview("隱私模式提示條") {
    PrivacyModeBanner(onTurnOff: {})
}
