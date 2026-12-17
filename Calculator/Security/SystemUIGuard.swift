import Foundation

/// Short-lived guard that distinguishes our own just-in-time permission prompts and
/// photo-deletion confirmations from real resign-active events (Control Center,
/// app switcher, notification shade, lock button).
///
/// The privacy overlay is always shown immediately on `willResignActive`, even while a
/// guard is active. Guards only keep the camera/vault session alive for the brief
/// period in which iOS shows one of our own system sheets. Backgrounding and
/// `protectedDataWillBecomeUnavailable` ignore guards and always hard-lock.
final class SystemUIGuard {
    static let shared = SystemUIGuard()

    private var activeTokens = Set<UUID>()

    private init() {}

    var isActive: Bool {
        !activeTokens.isEmpty
    }

    @discardableResult
    func begin() -> UUID {
        let token = UUID()
        activeTokens.insert(token)
        return token
    }

    func end(_ token: UUID) {
        activeTokens.remove(token)
    }

    func cancelAll() {
        activeTokens.removeAll()
    }
}
