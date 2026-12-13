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

    @Test("开启私密锁与解除保护均需实际验证；取消或失败保持原保护状态，退到后台重新锁定")
    func biometricEnableUnlockUnprotectAndBackgroundRelock() async throws {
        let (defaults, suiteName) = makeDefaults()
        let rssDir = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: rssDir)
        }

        let store = PrivacySettingsStore(defaults: defaults)
        let rssStore = RSSStore(storageDirectory: rssDir, privacyStore: store)
        let source = RSSSource(name: "私密源", url: "https://example.invalid/secret", sourceGroup: "私密组")
        rssStore.addSource(source)
        #expect(!store.needsUnlockForPrivateContent)

        // 开启保护时若验证取消或失败，不得启用保护也不得标记解锁
        let cancelAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .cancelled })
        let failAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .failed("failed") })
        let passAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .authenticated })

        #expect(await store.setBiometricLockEnabled(true, auth: cancelAuth) == .cancelled)
        #expect(!store.requireBiometricsForPrivateContent)
        #expect(!store.isPrivateContentUnlocked)

        #expect(await store.setBiometricLockEnabled(true, auth: failAuth) == .failed("failed"))
        #expect(!store.requireBiometricsForPrivateContent)

        // 验证成功后开启保护，当前前台会话已解锁
        #expect(await store.setBiometricLockEnabled(true, auth: passAuth) == .authenticated)
        #expect(store.requireBiometricsForPrivateContent)
        #expect(!store.needsUnlockForPrivateContent)

        // 设为私密并退到后台立即重新锁定
        store.setRSSSourcePrivate(true, sourceIDs: [source.id])
        store.setRSSGroupPrivate(true, groupName: "私密组")
        store.setBookSourcePrivate(true, sourceURLs: ["https://secret.book.invalid"])
        store.setBookSourceGroupPrivate(true, groupName: "隐秘书组")

        let shield = BackgroundPrivacyShield()
        shield.update(scenePhase: .background, privacyStore: store, auth: passAuth)
        #expect(store.needsUnlockForPrivateContent)
        shield.hide()

        // 锁定状态下取消私密（RSS 源、RSS 分组、书源、书源分组）若验证失败/取消，保护不得解除
        #expect(await store.applyRSSSourcesPrivate(false, sourceIDs: [source.id], store: rssStore, auth: cancelAuth) == .cancelled)
        #expect(store.isRSSSourceDirectlyPrivate(source.id))

        #expect(await store.applyRSSGroupPrivate(false, groupName: "私密组", store: rssStore, auth: failAuth) == .failed("failed"))
        #expect(store.isRSSGroupPrivate("私密组"))

        #expect(await store.applyBookSourcesPrivate(false, sourceURLs: ["https://secret.book.invalid"], auth: cancelAuth) == .cancelled)
        #expect(store.isBookSourceDirectlyPrivate("https://secret.book.invalid"))

        #expect(await store.applyBookSourceGroupPrivate(false, groupName: "隐秘书组", auth: failAuth) == .failed("failed"))
        #expect(store.isBookSourceGroupPrivate("隐秘书组"))

        // 通过验证后才能取消私密
        #expect(await store.applyRSSSourcesPrivate(false, sourceIDs: [source.id], store: rssStore, auth: passAuth) == .authenticated)
        #expect(!store.isRSSSourceDirectlyPrivate(source.id))
        #expect(!store.needsUnlockForPrivateContent)

        // 持久化并重建后，生物识别保护保留且默认重新锁定
        await store.flushPersistence()
        let reloaded = PrivacySettingsStore(defaults: defaults)
        #expect(reloaded.requireBiometricsForPrivateContent)
        #expect(reloaded.needsUnlockForPrivateContent)
        try await rssStore.flushPersistence()
    }

    @Test("存储损坏时进入受保护状态且不覆盖原始字节，仅在用户确认重设后恢复")
    func corruptedStorageFailsClosedAndPreservesRawBytes() async {
        let (defaults, suiteName) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let corruptedBytes = Data("{not-valid-json".utf8)
        defaults.set(corruptedBytes, forKey: PrivacySettingsStore.defaultsKey)

        let store = PrivacySettingsStore(defaults: defaults)
        #expect(store.storageCorrupted)
        #expect(store.requireBiometricsForPrivateContent)
        #expect(store.needsUnlockForPrivateContent)
        #expect(!store.recordSearchHistory)
        #expect(!store.recordReadingHistory)
        #expect(!store.showRecentSearches)
        #expect(!store.showRecentReading)
        #expect(store.hideAppPreviewInBackground)

        // 尝试修改配置时不得覆盖原始损坏数据，也不得关闭保护
        store.requireBiometricsForPrivateContent = false
        store.recordSearchHistory = true
        await store.flushPersistence()
        #expect(store.requireBiometricsForPrivateContent)
        #expect(defaults.data(forKey: PrivacySettingsStore.defaultsKey) == corruptedBytes)

        // 未通过验证时拒绝重设
        let cancelAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .cancelled })
        #expect(await store.resetCorruptedStorage(auth: cancelAuth) == .cancelled)
        #expect(store.storageCorrupted)
        #expect(defaults.data(forKey: PrivacySettingsStore.defaultsKey) == corruptedBytes)

        // 通过验证并确认重设后恢复正常存储
        let passAuth = BiometricPrivacyAuth(availabilityCheck: { true }, evaluator: { _ in .authenticated })
        #expect(await store.resetCorruptedStorage(auth: passAuth) == .authenticated)
        #expect(!store.storageCorrupted)
        await store.flushPersistence()
        #expect(defaults.data(forKey: PrivacySettingsStore.defaultsKey) != corruptedBytes)
    }

    @Test("后台遮罩仅在生物识别弹窗导致的 inactive 期间豁免，真正进入 background 时必须遮罩")
    func backgroundShieldDecisionMatrix() {
        #expect(!BackgroundPrivacyShield.shouldCover(scenePhase: .active, hidePreviewEnabled: true, isAuthenticating: false))
        #expect(BackgroundPrivacyShield.shouldCover(scenePhase: .inactive, hidePreviewEnabled: true, isAuthenticating: false))
        #expect(BackgroundPrivacyShield.shouldCover(scenePhase: .background, hidePreviewEnabled: true, isAuthenticating: false))

        // 生物识别弹窗导致 inactive 时不误盖遮罩；但若用户在验证期间切入后台，必须立即遮罩
        #expect(!BackgroundPrivacyShield.shouldCover(scenePhase: .inactive, hidePreviewEnabled: true, isAuthenticating: true))
        #expect(BackgroundPrivacyShield.shouldCover(scenePhase: .background, hidePreviewEnabled: true, isAuthenticating: true))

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
