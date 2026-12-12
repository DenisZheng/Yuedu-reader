import Foundation
import SwiftUI
import Testing
@testable import yuedu_app

@Suite("Face ID 生物识别保护与后台预览遮罩", .serialized)
@MainActor
struct BiometricAndBackgroundPrivacyTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suiteName = "yuedu.test.biometric.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        return (defaults, suiteName)
    }

    @Test("开启私密锁后需要验证才能解锁，取消或失败保持锁定，退到后台重新锁定")
    func biometricUnlockAndBackgroundRelock() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PrivacySettingsStore(defaults: defaults)
        #expect(!store.needsUnlockForPrivateContent)

        store.requireBiometricsForPrivateContent = true
        #expect(store.needsUnlockForPrivateContent)

        // 取消验证保持锁定
        let cancelAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .cancelled })
        let cancelResult = await cancelAuth.authenticate(reason: "test", privacyStore: store)
        #expect(cancelResult == .cancelled)
        #expect(store.needsUnlockForPrivateContent)

        // 验证失败保持锁定
        let failAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .failed("failed") })
        let failResult = await failAuth.authenticate(reason: "test", privacyStore: store)
        #expect(failResult == .failed("failed"))
        #expect(store.needsUnlockForPrivateContent)

        // 验证成功解锁
        let passAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .authenticated })
        let passResult = await passAuth.authenticate(reason: "test", privacyStore: store)
        #expect(passResult == .authenticated)
        #expect(!store.needsUnlockForPrivateContent)

        // 退到后台立即重新锁定
        let shield = BackgroundPrivacyShield()
        shield.update(scenePhase: .background, privacyStore: store, auth: passAuth)
        #expect(store.needsUnlockForPrivateContent)
        shield.hide()

        // 冷启动重建后配置保留，且默认处于锁定状态
        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(reloaded.requireBiometricsForPrivateContent)
        #expect(reloaded.needsUnlockForPrivateContent)
    }

    @Test("后台遮罩仅在开启保护且非生物识别验证中时覆盖 inactive/background")
    func backgroundShieldDecisionMatrix() {
        #expect(!BackgroundPrivacyShield.shouldCover(scenePhase: .active, hidePreviewEnabled: true, isAuthenticating: false))
        #expect(BackgroundPrivacyShield.shouldCover(scenePhase: .inactive, hidePreviewEnabled: true, isAuthenticating: false))
        #expect(BackgroundPrivacyShield.shouldCover(scenePhase: .background, hidePreviewEnabled: true, isAuthenticating: false))

        // 生物识别弹窗导致 inactive 时不误盖遮罩
        #expect(!BackgroundPrivacyShield.shouldCover(scenePhase: .inactive, hidePreviewEnabled: true, isAuthenticating: true))

        // 关闭开关时永不遮罩
        #expect(!BackgroundPrivacyShield.shouldCover(scenePhase: .inactive, hidePreviewEnabled: false, isAuthenticating: false))
        #expect(!BackgroundPrivacyShield.shouldCover(scenePhase: .background, hidePreviewEnabled: false, isAuthenticating: false))
    }

    @Test("Info.plist 已声明 NSFaceIDUsageDescription 权限文案")
    func infoPlistHasFaceIDUsageDescription() {
        let value = Bundle.main.object(forInfoDictionaryKey: "NSFaceIDUsageDescription") as? String
        #expect(value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
    }
}
