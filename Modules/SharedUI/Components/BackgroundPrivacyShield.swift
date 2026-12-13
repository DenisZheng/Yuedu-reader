import SwiftUI
import UIKit

/// 切换应用或退到后台时为所有活动窗口覆盖系统模糊遮罩，防止多工预览露出阅读或观看画面。
@MainActor
final class BackgroundPrivacyShield {
    static let shared = BackgroundPrivacyShield()

    private static let shieldTag = 0x5955_4544 // "YUED"
    private(set) var isShowing = false

    /// 供单元测试和场景切换共用：生物识别弹窗引起的 inactive 不误触发遮罩，但真正进入 background 必须遮罩。
    nonisolated static func shouldCover(
        scenePhase: ScenePhase,
        hidePreviewEnabled: Bool,
        isAuthenticating: Bool
    ) -> Bool {
        guard hidePreviewEnabled else { return false }
        switch scenePhase {
        case .active:
            return false
        case .inactive:
            return !isAuthenticating
        case .background:
            return true
        @unknown default:
            return true
        }
    }

    func update(
        scenePhase: ScenePhase,
        privacyStore: PrivacySettingsStore = .shared,
        auth: BiometricPrivacyAuth = .shared
    ) {
        if scenePhase == .background {
            privacyStore.lockPrivateContent()
        }
        let cover = Self.shouldCover(
            scenePhase: scenePhase,
            hidePreviewEnabled: privacyStore.hideAppPreviewInBackground,
            isAuthenticating: auth.isAuthenticating
        )
        if cover {
            show()
        } else {
            hide()
        }
    }

    func show() {
        guard !isShowing else { return }
        isShowing = true
        for window in targetWindows() {
            guard window.viewWithTag(Self.shieldTag) == nil else { continue }
            let shield = makeShieldView(frame: window.bounds)
            window.addSubview(shield)
        }
    }

    func hide() {
        guard isShowing else { return }
        isShowing = false
        for window in targetWindows() {
            window.viewWithTag(Self.shieldTag)?.removeFromSuperview()
        }
    }

    private func targetWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { !$0.isHidden && $0.windowLevel == .normal }
    }

    private func makeShieldView(frame: CGRect) -> UIView {
        let effectView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        effectView.frame = frame
        effectView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        effectView.tag = Self.shieldTag
        effectView.isAccessibilityElement = false

        let icon = UIImageView(image: UIImage(systemName: "lock.shield.fill"))
        icon.tintColor = DSUIColor.textSecondary
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .largeTitle)
        icon.adjustsImageSizeForAccessibilityContentSizeCategory = true
        icon.translatesAutoresizingMaskIntoConstraints = false
        effectView.contentView.addSubview(icon)
        NSLayoutConstraint.activate([
            icon.centerXAnchor.constraint(equalTo: effectView.contentView.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: effectView.contentView.centerYAnchor)
        ])
        return effectView
    }
}

/// 预览后台隐私模糊遮罩视觉效果。
private struct BackgroundPrivacyShieldPreview: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.regularMaterial).ignoresSafeArea()
            Image(systemName: "lock.shield.fill")
                .font(DSFont.largeTitle)
                .foregroundStyle(DSColor.textSecondary)
                .accessibilityHidden(true)
        }
    }
}

#Preview("背景隱私模糊遮罩") {
    BackgroundPrivacyShieldPreview()
}
