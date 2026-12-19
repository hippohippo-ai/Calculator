import UIKit

/// Full-screen black window placed above everything the app draws. It is shown
/// synchronously on `willResignActive`, `didEnterBackground` and
/// `protectedDataWillBecomeUnavailable`, and hides again when the app becomes active.
///
/// Using a separate `UIWindow` at `.alert + 1` guarantees that the app switcher snapshot
/// never captures the vault or the camera screen, even if the current view is mid-transition.
final class PrivacyShield {
    static let shared = PrivacyShield()

    private var overlayWindow: UIWindow?

    private init() {}

    func show() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.show() }
            return
        }
        guard let scene = Self.candidateScene() else { return }
        if let overlayWindow = overlayWindow, overlayWindow.windowScene === scene {
            overlayWindow.isHidden = false
            return
        }
        // The scene was recreated or the cached window is stale: bind a fresh overlay to
        // the current scene instead of keeping a hidden window on a dead scene.
        overlayWindow?.isHidden = true
        overlayWindow = nil
        let window = UIWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level.alert + 1
        window.backgroundColor = .black
        window.isOpaque = true
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        window.rootViewController = controller
        overlayWindow = window
        window.isHidden = false
    }

    func hide() {
        if !Thread.isMainThread {
            DispatchQueue.main.async { [weak self] in self?.hide() }
            return
        }
        overlayWindow?.isHidden = true
    }

    private static func candidateScene() -> UIWindowScene? {
        // Only app windows are candidates. Ignore system-owned scenes (for example the
        // keyboard input scene) so the shield is never attached to the wrong scene.
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        if let active = scenes.first(where: { $0.activationState == .foregroundActive }) {
            return active
        }
        if let inactive = scenes.first(where: { $0.activationState == .foregroundInactive }) {
            return inactive
        }
        return scenes.first
    }
}
