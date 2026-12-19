import Foundation
import LocalAuthentication

/// Availability of Face ID specifically. Touch ID-only devices count as unsupported
/// because the setting is defined as Face ID.
enum FaceIDSupportStatus: Equatable {
    case available
    case notEnrolled
    case passcodeNotSet
    case temporarilyLockedOut
    case unavailable
    case unsupported

    var isAvailable: Bool {
        if case .available = self { return true }
        return false
    }

    var message: String {
        switch self {
        case .available:
            return "开启后，在计算器输入正确解锁密码并长按 = 后，还需通过面容 ID 验证才会进入隐藏图库；关闭时输入密码后直接进入隐藏图库。"
        case .notEnrolled:
            return "此设备支持 Face ID，但尚未录入面容。请先在系统“设置”中录入面容 ID，再回来开启。"
        case .passcodeNotSet:
            return "请先在系统“设置”中设置设备密码并录入面容 ID，再回来开启。"
        case .temporarilyLockedOut:
            return "面容 ID 已暂时锁定。请先用设备密码解锁一次，再回来开启。"
        case .unavailable:
            return "Face ID 当前不可用：可能此设备不支持 Face ID、尚未录入面容，或 Face ID 被系统限制。请检查系统设置后重试。"
        case .unsupported:
            return "此设备不支持 Face ID，或尚未在系统设置中录入面容 ID，无法开启。"
        }
    }
}

/// Thin LocalAuthentication wrapper used for the Face ID unlock option.
enum FaceIDAuthenticator {
    /// Neutral wording so the system Face ID sheet never reveals the hidden vault.
    static let unlockReason = "验证面容 ID 以继续"

    /// Checks Face ID hardware support and whether Face ID is currently usable (enrolled,
    /// passcode set, not locked out). Must be called on the main thread.
    static func supportStatus() -> FaceIDSupportStatus {
        let context = LAContext()
        var authError: NSError?
        let canEvaluate = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &authError)
        if canEvaluate {
            // Hardware support is confirmed only when biometry is usable and is Face ID.
            return context.biometryType == .faceID ? .available : .unsupported
        }
        if let error = authError as? LAError {
            switch error.code {
            case .biometryNotEnrolled:
                return context.biometryType == .faceID ? .notEnrolled : .unavailable
            case .passcodeNotSet:
                return .passcodeNotSet
            case .biometryLockout:
                return .temporarilyLockedOut
            default:
                break
            }
        }
        return context.biometryType == .faceID ? .unavailable : .unsupported
    }

    /// Creates a context for a Face ID-only evaluation. The device-passcode fallback
    /// button is removed because it must not replace the app's own password gate.
    static func makeUnlockContext() -> LAContext {
        let context = LAContext()
        context.localizedFallbackTitle = ""
        context.localizedCancelTitle = "取消"
        return context
    }
}
