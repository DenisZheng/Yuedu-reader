import Foundation
import LocalAuthentication
import Observation

/// 生物识别与设备密码验证入口，用于保护私密来源和隐私管理页面。
@MainActor
@Observable
final class BiometricPrivacyAuth {
    static let shared = BiometricPrivacyAuth()

    enum Outcome: Equatable, Sendable {
        case authenticated
        case cancelled
        case unavailable(String)
        case failed(String)
    }

    typealias Evaluator = @Sendable (String) async -> Outcome

    /// 系统验证弹窗展示期间为 true，避免后台遮罩误触发闪烁。
    private(set) var isAuthenticating = false

    private let evaluator: Evaluator
    private let availabilityCheck: @Sendable () -> Bool

    init(
        availabilityCheck: @escaping @Sendable () -> Bool = BiometricPrivacyAuth.defaultCanEvaluate,
        evaluator: @escaping Evaluator = BiometricPrivacyAuth.defaultEvaluate
    ) {
        self.availabilityCheck = availabilityCheck
        self.evaluator = evaluator
    }

    var canAuthenticate: Bool {
        availabilityCheck()
    }

    func authenticate(reason: String, privacyStore: PrivacySettingsStore = .shared) async -> Outcome {
        guard !isAuthenticating else { return .cancelled }
        isAuthenticating = true
        defer { isAuthenticating = false }

        let outcome = await evaluator(reason)
        if outcome == .authenticated {
            privacyStore.markPrivateContentUnlocked()
        }
        return outcome
    }

    nonisolated static func defaultCanEvaluate() -> Bool {
        let context = LAContext()
        var error: NSError?
        return context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
    }

    nonisolated static func defaultEvaluate(reason: String) async -> Outcome {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return .unavailable(error?.localizedDescription ?? localized("此裝置尚未設定 Face ID、Touch ID 或解鎖密碼。"))
        }
        do {
            let success = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
            return success ? .authenticated : .failed(localized("驗證未通過"))
        } catch let laError as LAError {
            switch laError.code {
            case .userCancel, .systemCancel, .appCancel:
                return .cancelled
            case .passcodeNotSet, .biometryNotAvailable, .biometryNotEnrolled:
                return .unavailable(laError.localizedDescription)
            default:
                return .failed(laError.localizedDescription)
            }
        } catch {
            return .failed(error.localizedDescription)
        }
    }
}
