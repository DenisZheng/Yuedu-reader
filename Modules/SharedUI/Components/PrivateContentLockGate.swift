import SwiftUI

/// 私密内容访问门禁：需要生物识别或设备密码解锁前不渲染底层私密内容。
struct PrivateContentLockGate<Content: View>: View {
    let isLocked: Bool
    let reason: String
    @ViewBuilder let content: () -> Content

    @State private var attemptedInitialUnlock = false
    @State private var errorMessage: String?

    init(
        isLocked: Bool,
        reason: String = localized("驗證身份以存取私密內容"),
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.isLocked = isLocked
        self.reason = reason
        self.content = content
    }

    var body: some View {
        if isLocked {
            VStack(spacing: DSSpacing.lg) {
                ContentUnavailableView {
                    UnavailableLabel(localized("私密內容已鎖定"), systemImage: "lock.shield.fill")
                } description: {
                    Text(errorMessage ?? localized("需要驗證身份以檢視此私密內容"))
                        .font(DSFont.unavailableDescription)
                        .foregroundStyle(DSColor.textSecondary)
                } actions: {
                    Button {
                        Task { await requestUnlock() }
                    } label: {
                        Label(localized("驗證以解鎖"), systemImage: "faceid")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .accessibilityIdentifier("privacy.lock.unlockButton")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .task(id: isLocked) {
                guard isLocked, !attemptedInitialUnlock else { return }
                attemptedInitialUnlock = true
                await requestUnlock()
            }
            .onChange(of: isLocked) { _, locked in
                if !locked {
                    attemptedInitialUnlock = false
                    errorMessage = nil
                }
            }
        } else {
            content()
        }
    }

    private func requestUnlock() async {
        errorMessage = nil
        let outcome = await BiometricPrivacyAuth.shared.authenticate(reason: reason)
        switch outcome {
        case .authenticated, .cancelled:
            break
        case .unavailable(let message), .failed(let message):
            errorMessage = message
        }
    }
}

#Preview("私密內容鎖定門禁") {
    PrivateContentLockGate(isLocked: true) {
        Text("私密內容")
    }
}
