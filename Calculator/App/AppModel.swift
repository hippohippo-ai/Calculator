import Foundation
import Darwin
import SwiftUI
import UIKit
import Combine
import CryptoKit
import Photos
import PhotosUI
import LocalAuthentication

/// Application coordinator: screen state, lock lifecycle, camera session ownership,
/// imports, exports, password changes and cleanup.
///
/// All public methods are intended to be called on the main thread. Long-running service
/// work happens on dedicated queues and resumes callbacks on the main queue.
final class AppModel: NSObject, ObservableObject {
    enum Screen: Equatable {
        case calculator
        case vault
        case camera
    }

    // MARK: - Published UI state

    @Published var screen: Screen = .calculator {
        didSet {
            guard oldValue != screen else { return }
            refreshSceneCaptureWatch()
        }
    }
    @Published var isCovered = false
    /// True while the active window scene is being recorded or mirrored.
    @Published private(set) var isSceneCaptured = false
    @Published private(set) var calculatorResetID = UUID()
    @Published private(set) var isDefaultGalleryPassword = true
    @Published private(set) var isLegacyGalleryPassword = false
    @Published private(set) var isDefaultExportPassword = true
    @Published private(set) var currentProfile: VaultProfile = .primary
    @Published private(set) var hasDecoyVaultConfigured = false
    @Published private(set) var importProgress: ImportProgressInfo?
    @Published private(set) var exportProgress: ExportProgressInfo?
    @Published var shareRequest: ExportShareRequest?
    /// Alert currently on screen. Assigning a new value replaces any previous alert and
    /// restarts the auto-dismiss timer when the new alert asks for one.
    @Published var alert: AppAlert? {
        didSet { scheduleAlertAutoDismiss() }
    }
    @Published var categoryFocusRequest: CategoryFocusRequest?
    /// True from the moment the user exits the camera until saves/teardown complete.
    @Published private(set) var isStoppingCamera = false

    // MARK: - Services

    let settings: SettingsStore
    let passwords: PasswordService
    let paths: VaultPaths
    let repository: VaultRepository
    let hardware: CameraHardwareService
    let cameraService: CameraService
    let exporter: ArchiveExporter
    let volumeMonitor: VolumeButtonMonitor

    // MARK: - Private state

    private var importTask: Task<Void, Never>?
    private var exportCancelled = false
    private var alertAutoDismissWorkItem: DispatchWorkItem?
    /// Alert raised while the app was still inactive (a system prompt was closing). It is
    /// shown once the app is active again.
    private var pendingAlertAfterActivation: (epoch: UUID, screen: Screen, alert: AppAlert)?
    /// Camera errors are never shown on the calculator disguise screen; they are held
    /// here and shown after the next successful gallery unlock.
    private var pendingCameraErrorAlert: AppAlert?
    /// Export sessions whose share sheet was dismissed by backgrounding. Their temp
    /// directories are erased after a short grace period so an external share target can
    /// finish reading the archive, while `finishShare` and unlock cleanup must not erase
    /// them early.
    private var deferredShares: [UUID: ExportShareRequest] = [:]
    private var deferredShareDirectories: Set<URL> {
        Set(deferredShares.values.map { $0.sessionDirectory })
    }
    /// True while the disguise calculator shows a non-idle value (for example a partially
    /// typed unlock candidate). The app-switcher snapshot is covered only in that case.
    private var calculatorHasActiveInput = false
    private var unlockAttemptInFlight = false
    private var cameraSessionProfile: VaultProfile = .primary
    /// User brightness captured before the discreet camera dims the display. Non-nil only
    /// while the camera brightness override is active.
    private var brightnessBeforeCamera: CGFloat?
    /// Re-asserts minimum brightness while the camera screen is active so system
    /// auto-brightness, Control Center or other system changes cannot raise it.
    private var brightnessLockTimer: Timer?
    /// Polls the scene capture state while vault or camera content is on screen.
    private var sceneCaptureTimer: Timer?
    /// Single-instance camera drain state. A lock-screen transition fires both
    /// willResignActive and didEnterBackground; the second call must reuse the first drain.
    private struct CameraDrainSession {
        let id: UUID
        var epoch: UUID
        var preservingActiveShare: Bool
        var skipExporterCleanup: Bool
        /// True after the background-task expiration path has already released keys and
        /// cleaned temporary data; the stop callback still clears the session afterwards.
        var cleanupDone: Bool
        var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    }
    private var cameraDrain: CameraDrainSession?
    /// Set only by lock/background transitions when the user opted into terminating after
    /// a complete save + vault lock. Cleared when the app becomes active again.
    private var shouldTerminateAfterLockDrain = false
    private var isTerminationScheduled = false
    private let unlockRateLimiter = UnlockRateLimiter()
    private let passwordChangeLimiter = UnlockRateLimiter(account: "vault.pwdchange.ratelimit.v1")
    private let decoySetupLimiter = UnlockRateLimiter(account: "vault.decoysetup.ratelimit.v1")
    private let passwordWorkQueue = DispatchQueue(label: "com.discreetvault.security.password", qos: .userInitiated)
    /// Invalidates in-flight password checks and Face ID prompts after a lock or unlock.
    private var unlockSessionID = UUID()
    private var activeFaceIDRequestID: UUID?
    private var activeFaceIDContext: LAContext?
    /// Changes on every unlock and hard lock. Async import callbacks from an older epoch
    /// are ignored so they can never update a new session's UI.
    private var vaultEpoch = UUID()

    // MARK: - Lifecycle

    override init() {
        let paths = VaultPaths()
        let decoyPaths = VaultPaths(profile: .decoy)
        let hardware = CameraHardwareService()
        let cameraService = CameraService(hardware: hardware, paths: paths)
        let exporter = ArchiveExporter(
            exportTempDirectory: paths.exportTempDirectory,
            secondaryExportTempDirectory: decoyPaths.exportTempDirectory
        )

        self.paths = paths
        self.settings = SettingsStore()
        self.passwords = PasswordService()
        self.repository = VaultRepository(paths: paths)
        self.hardware = hardware
        self.cameraService = cameraService
        self.exporter = exporter
        self.volumeMonitor = VolumeButtonMonitor.shared

        super.init()
        bootstrap()
        wireServices()
        registerLifecycleObservers()
    }

    deinit {
        brightnessLockTimer?.invalidate()
        sceneCaptureTimer?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    private func bootstrap() {
        do {
            isDefaultGalleryPassword = try passwords.bootstrapGalleryIfNeeded()
        } catch {
            isDefaultGalleryPassword = true
        }
        do {
            try passwords.bootstrapExportPasswordIfNeeded()
        } catch {
            // The export sheet surfaces a clear error if the export password is unavailable.
        }
        if (try? passwords.decoyVaultExists()) == true {
            // Existing decoy vaults from older builds get their own export password item.
            try? passwords.bootstrapExportPasswordIfNeeded(profile: .decoy)
        }
        isLegacyGalleryPassword = passwords.isUsingLegacyGalleryPasswordFormat(profile: .primary)
        isDefaultExportPassword = passwords.isUsingDefaultExportPassword()
        hasDecoyVaultConfigured = passwords.hasDecoyVaultConfigured

        do {
            try paths.prepare()
        } catch {
            // Storage errors are surfaced when the user tries to unlock the vault.
        }
        let decoyRoot = VaultPaths(profile: .decoy).root
        if FileManager.default.fileExists(atPath: decoyRoot.path) {
            // Keep an existing decoy vault out of backups even before it is next unlocked.
            try? SecureFileStore.excludeFromBackup(at: decoyRoot)
        }
        SecureFileStore.removeContents(of: paths.exportTempDirectory)
        SecureFileStore.removeContents(of: VaultPaths(profile: .decoy).exportTempDirectory)

        // Drop lenses that are unavailable or incompatible with this device while keeping
        // the user's valid choices. An empty selection is allowed and falls back at runtime.
        let sanitized = hardware.sanitizeSelection(settings.selectedLenses)
        if !sanitized.isEmpty, sanitized != settings.selectedLenses {
            settings.selectedLenses = sanitized
        }
    }

    private func wireServices() {
        cameraService.mediaDelivery = { [weak self] pending, completion in
            guard let self = self else {
                completion(.failed)
                return
            }
            self.deliverCameraMedia(pending, completion: completion)
        }
        cameraService.onError = { [weak self] error in
            self?.handleCameraError(error)
        }
    }

    private func registerLifecycleObservers() {
        let center = NotificationCenter.default
        center.addObserver(
            self,
            selector: #selector(handleWillResignActive),
            name: UIApplication.willResignActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleDidBecomeActive),
            name: UIApplication.didBecomeActiveNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleProtectedDataUnavailable),
            name: UIApplication.protectedDataWillBecomeUnavailableNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleScreenBrightnessChanged),
            name: UIScreen.brightnessDidChangeNotification,
            object: nil
        )
        center.addObserver(
            self,
            selector: #selector(handleScreenCaptureChanged),
            name: UIScreen.capturedDidChangeNotification,
            object: nil
        )
    }

    // MARK: - Screen capture protection

    @objc private func handleScreenCaptureChanged() {
        if Thread.isMainThread {
            updateSceneCaptureState()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.updateSceneCaptureState()
            }
        }
    }

    /// Keeps the capture poll running while vault or camera content is visible and
    /// updates the blackout shield immediately.
    private func refreshSceneCaptureWatch() {
        updateSceneCaptureState()
        if screen != .calculator {
            if sceneCaptureTimer == nil {
                let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                    self?.updateSceneCaptureState()
                }
                timer.tolerance = 0.2
                RunLoop.main.add(timer, forMode: .common)
                sceneCaptureTimer = timer
            }
        } else {
            sceneCaptureTimer?.invalidate()
            sceneCaptureTimer = nil
        }
    }

    /// Reads the active scene's capture state (screen recording, mirroring or remote
    /// control). While vault or camera content is visible, the PrivacyShield window sits
    /// above every app window, including full-screen viewers and editors, so a capture
    /// never sees decrypted media.
    private func updateSceneCaptureState() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { [weak self] in
                self?.updateSceneCaptureState()
            }
            return
        }
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.session.role == .windowApplication }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first
        let captured = scene?.traitCollection.sceneCaptureState == .active
        if isSceneCaptured != captured {
            isSceneCaptured = captured
        }
        let needsCaptureShield = captured && screen != .calculator
        if needsCaptureShield {
            PrivacyShield.shared.show()
        } else if !isCovered {
            PrivacyShield.shared.hide()
        }
    }

    // MARK: - Lock / unlock

    /// Called from the calculator's long-pressed `=` key with the typed sequence.
    /// Password derivation runs off the main thread and never blocks the calculator. A wrong
    /// candidate returns silently so the calculator simply shows its normal result. When the
    /// password is correct and Face ID is enabled, Face ID must succeed before the vault
    /// unlocks; when Face ID is off, the vault unlocks directly.
    func attemptUnlock(with candidate: String) {
        guard screen == .calculator, activeFaceIDRequestID == nil, !unlockAttemptInFlight else { return }
        guard unlockRateLimiter.canAttempt() else { return }
        unlockAttemptInFlight = true
        let sessionID = unlockSessionID
        let service = passwords
        let workQueue = passwordWorkQueue
        workQueue.async { [weak self] in
            let outcome: Result<UnlockedVaultAccess, Error>
            do {
                outcome = .success(try service.unlockAnyVault(with: candidate))
            } catch {
                outcome = .failure(error)
            }
            DispatchQueue.main.async {
                self?.handleUnlockPasswordOutcome(outcome, sessionID: sessionID)
            }
        }
    }

    private func handleUnlockPasswordOutcome(_ outcome: Result<UnlockedVaultAccess, Error>, sessionID: UUID) {
        if unlockSessionID == sessionID {
            unlockAttemptInFlight = false
        }
        guard screen == .calculator,
              unlockSessionID == sessionID,
              activeFaceIDRequestID == nil else { return }
        guard unlockRateLimiter.canAttempt() else { return }
        switch outcome {
        case .failure(let error):
            // Only an actually wrong password counts toward backoff. A transient Keychain
            // read failure must not silently lock out the real owner.
            if let passwordError = error as? PasswordServiceError,
               passwordError == .incorrectPassword {
                unlockRateLimiter.recordFailure()
            }
            return
        case .success(let access):
            // A decoy unlock must not reset the wrong-password counter; otherwise a decoy
            // holder can alternate guesses at the primary password with decoy unlocks and
            // bypass the cooldown forever. Only a real primary unlock clears the state.
            if access.profile == .primary {
                unlockRateLimiter.recordSuccess()
            }
            if settings.faceIDEnabled {
                beginFaceIDUnlock(with: access, sessionID: sessionID)
            } else {
                finishGalleryUnlock(with: access)
            }
        }
    }

    private func beginFaceIDUnlock(with access: UnlockedVaultAccess, sessionID: UUID) {
        // Face ID is enabled by the user, so a successful Face ID check is mandatory while
        // Face ID is usable. A temporary lockout requires the device passcode first; if
        // Face ID has been removed or disabled at the system level (which cannot be done
        // without the device passcode), turn the option off instead of stranding the user
        // outside the vault and Settings.
        let status = FaceIDAuthenticator.supportStatus()
        switch status {
        case .available:
            break
        case .temporarilyLockedOut:
            return
        case .notEnrolled, .passcodeNotSet, .unsupported, .unavailable:
            settings.faceIDEnabled = false
            finishGalleryUnlock(with: access)
            return
        }

        // The system Face ID sheet triggers resign-active; SystemUIGuard keeps the session
        // alive for that sheet while the privacy shield still covers the app.
        let requestID = UUID()
        let context = FaceIDAuthenticator.makeUnlockContext()
        activeFaceIDRequestID = requestID
        activeFaceIDContext = context
        let guardToken = SystemUIGuard.shared.begin()
        context.evaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            localizedReason: FaceIDAuthenticator.unlockReason
        ) { [weak self] success, _ in
            DispatchQueue.main.async {
                SystemUIGuard.shared.end(guardToken)
                guard let self = self, self.activeFaceIDRequestID == requestID else { return }
                self.activeFaceIDRequestID = nil
                self.activeFaceIDContext = nil
                guard success,
                      self.screen == .calculator,
                      self.unlockSessionID == sessionID else {
                    return
                }
                self.finishGalleryUnlock(with: access)
            }
        }
    }

    private func finishGalleryUnlock(with access: UnlockedVaultAccess) {
        guard screen == .calculator else { return }
        do {
            try repository.unlock(with: access.masterKey, profile: access.profile)
        } catch {
            // The password was correct but storage failed. Do not misreport it as a wrong
            // password; show a neutral storage error and leave the calculator usable.
            presentAlertWhenActive(AppAlert(title: "无法打开图库", message: error.localizedDescription))
            return
        }
        cameraService.updatePaths(VaultPaths(profile: access.profile))
        currentProfile = access.profile
        if access.profile == .decoy {
            try? passwords.bootstrapExportPasswordIfNeeded(profile: .decoy)
        }

        unlockSessionID = UUID()
        isDefaultGalleryPassword = passwords.isUsingGalleryDefaultPassword(profile: access.profile)
        isLegacyGalleryPassword = passwords.isUsingLegacyGalleryPasswordFormat(profile: access.profile)
        isDefaultExportPassword = passwords.isUsingDefaultExportPassword(profile: access.profile)
        vaultEpoch = UUID()
        let epoch = vaultEpoch
        // Queue transient cleanup before the vault becomes visible. The repository's serial
        // queue runs it before any viewer or import work started from the new session, so a
        // late timer can never delete files those tasks are using.
        repository.cleanupTransientDirectories()
        alert = nil
        calculatorHasActiveInput = false
        screen = .vault
        UIApplication.shared.isIdleTimerDisabled = false
        restoreScreenBrightness()
        exporter.cleanupIdleTempDirectories(excluding: deferredShareDirectories)
        if access.profile == .primary, let pendingError = pendingCameraErrorAlert {
            pendingCameraErrorAlert = nil
            presentAlertWhenActive(pendingError)
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            guard let self = self, self.screen == .vault, self.vaultEpoch == epoch else { return }
            // A camera drain from a previous exit may still be finishing or encrypting.
            // It triggers recovery itself in completeCameraDrain once it is fully idle,
            // so recovery never imports a file that is still being written.
            guard !self.cameraService.isBusy else { return }
            self.repository.recoverPendingWorkingFiles()
        }
    }

    /// Runs a one-time Face ID check before the Settings toggle is allowed to turn Face ID
    /// on. The check is wrapped in SystemUIGuard so the system Face ID sheet does not
    /// hard-lock the vault; the privacy shield still covers the app while it is shown.
    func confirmFaceIDForEnabling(completion: @escaping (Bool) -> Void) {
        guard screen == .vault, activeFaceIDRequestID == nil else {
            completion(false)
            return
        }
        guard FaceIDAuthenticator.supportStatus() == .available else {
            completion(false)
            return
        }
        let requestID = UUID()
        let epoch = vaultEpoch
        let context = FaceIDAuthenticator.makeUnlockContext()
        activeFaceIDRequestID = requestID
        activeFaceIDContext = context
        let guardToken = SystemUIGuard.shared.begin()
        context.evaluatePolicy(
            .deviceOwnerAuthenticationWithBiometrics,
            localizedReason: FaceIDAuthenticator.unlockReason
        ) { [weak self] success, _ in
            DispatchQueue.main.async {
                SystemUIGuard.shared.end(guardToken)
                guard let self = self else {
                    completion(false)
                    return
                }
                guard self.activeFaceIDRequestID == requestID else {
                    completion(false)
                    return
                }
                self.activeFaceIDRequestID = nil
                self.activeFaceIDContext = nil
                let stillUnlocked = self.screen == .vault && self.vaultEpoch == epoch
                completion(success && stillUnlocked)
            }
        }
    }

    // MARK: - Passwords

    func currentExportPassword() -> String? {
        try? passwords.currentExportPassword(profile: currentProfile)
    }

    /// True when the saved default export password contains unsupported characters and
    /// must be reset in Settings before it can be used for encrypted exports.
    func isStoredExportPasswordUnsupported() -> Bool {
        passwords.isStoredExportPasswordUnsupported(profile: currentProfile)
    }

    /// Re-wraps the vault master key under a new password off the main thread (PBKDF2 is
    /// intentionally expensive). completion is delivered on the main queue.
    func changeGalleryPassword(
        oldPassword: String,
        newPassword: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard passwordChangeLimiter.canAttempt() else {
            completion(.failure(PasswordServiceError.cryptoFailure("操作过于频繁，请稍后再试。")))
            return
        }
        // Count every change attempt, successful or not, and never reset on success. A
        // successful decoy change must not give an attacker unlimited probes at the
        // primary password through the conflict check.
        passwordChangeLimiter.recordFailure()
        let profile = currentProfile
        let service = passwords
        passwordWorkQueue.async { [weak self] in
            let result: Result<Void, Error>
            do {
                try service.changeGalleryPassword(
                    oldPassword: oldPassword,
                    newPassword: newPassword,
                    profile: profile
                )
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self = self else {
                    completion(result)
                    return
                }
                if case .success = result {
                    self.isDefaultGalleryPassword = service.isUsingGalleryDefaultPassword(profile: profile)
                    self.isLegacyGalleryPassword = service.isUsingLegacyGalleryPasswordFormat(profile: profile)
                }
                completion(result)
            }
        }
    }

    /// Each vault profile has its own export password item. The change is authorized with
    /// the unlock password of the vault the user is currently in, so the decoy vault can
    /// never read or overwrite the primary vault's export password. Runs off the main
    /// thread and delivers completion on the main queue.
    func changeExportPassword(
        galleryPassword: String,
        newPassword: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        let profile = currentProfile
        let service = passwords
        passwordWorkQueue.async { [weak self] in
            let result: Result<Void, Error>
            do {
                try service.changeExportPassword(
                    galleryPassword: galleryPassword,
                    newPassword: newPassword,
                    profile: profile
                )
                result = .success(())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                guard let self = self else {
                    completion(result)
                    return
                }
                if case .success = result {
                    self.isDefaultExportPassword = service.isUsingDefaultExportPassword(profile: profile)
                }
                completion(result)
            }
        }
    }

    var isDecoySession: Bool { currentProfile == .decoy }

    /// Creates the independent decoy vault. Only available from the primary vault.
    /// Password derivation runs off the main thread so the UI stays responsive.
    func configureDecoyPassword(
        primaryPassword: String,
        decoyPassword: String,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        guard decoySetupLimiter.canAttempt() else {
            completion(.failure(PasswordServiceError.cryptoFailure("操作过于频繁，请稍后再试。")))
            return
        }
        let service = passwords
        let profile = currentProfile
        passwordWorkQueue.async { [weak self] in
            let result: Result<Void, Error>
            if profile == .decoy {
                // Inside the decoy vault, present the same form and checks as the primary
                // vault without revealing that this is not the primary vault or touching
                // any real vault data.
                if !service.verifyGalleryPassword(primaryPassword, profile: .decoy) {
                    result = .failure(PasswordServiceError.incorrectPassword)
                } else if !PasswordPolicy.isValidGalleryPassword(decoyPassword) {
                    result = .failure(PasswordServiceError.invalidNewGalleryPassword)
                } else if service.verifyGalleryPassword(decoyPassword, profile: .decoy) {
                    result = .failure(PasswordServiceError.cryptoFailure("诱饵密码不能与主图库解锁密码相同。"))
                } else {
                    result = .failure(PasswordServiceError.cryptoFailure("当前无法创建新的空间，请确认原密码或稍后再试。"))
                }
            } else {
                do {
                    try service.configureDecoyPassword(primaryPassword: primaryPassword, decoyPassword: decoyPassword)
                    result = .success(())
                } catch {
                    result = .failure(error)
                }
            }
            DispatchQueue.main.async {
                guard let self = self else {
                    completion(result)
                    return
                }
                switch result {
                case .success:
                    self.decoySetupLimiter.recordSuccess()
                    self.hasDecoyVaultConfigured = service.hasDecoyVaultConfigured
                case .failure(let error):
                    if let passwordError = error as? PasswordServiceError {
                        switch passwordError {
                        case .incorrectPassword, .cryptoFailure:
                            self.decoySetupLimiter.recordFailure()
                        default:
                            break
                        }
                    }
                }
                completion(result)
            }
        }
    }

    /// Erases the decoy vault, its envelope and its export password. Only available from
    /// the primary vault. completion(true) means the directory and Keychain items are gone.
    func removeDecoyVault(completion: @escaping (Bool) -> Void) {
        guard currentProfile == .primary else {
            completion(false)
            return
        }
        let service = passwords
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let removed = service.removeDecoyVault()
            DispatchQueue.main.async {
                guard let self = self else {
                    completion(removed)
                    return
                }
                self.hasDecoyVaultConfigured = service.hasDecoyVaultConfigured
                completion(removed)
            }
        }
    }

    // MARK: - App lifecycle & hard lock

    /// Manual lock triggered from the gallery. Uses the same safe cleanup path as
    /// backgrounding and device locking (stops work, clears temporaries, resets calculator).
    func lockVaultNow() {
        hardLock()
    }

    /// The calculator is the disguise screen and contains no vault content. Keeping it
    /// visible in the app switcher avoids a suspicious all-black card, unless it currently
    /// shows an active/partial calculation that could reveal a typed unlock candidate.
    /// Vault, camera and an active share sheet always get the opaque privacy cover.
    private var shouldApplyPrivacyCover: Bool {
        screen != .calculator || shareRequest != nil || calculatorHasActiveInput
    }

    private var hasActiveShareSheet: Bool {
        shareRequest != nil && exportProgress == nil
    }

    /// Called by `CalculatorView` as its display/operation changes so backgrounding can
    /// cover partially typed unlock input without blacking out an idle calculator.
    func setCalculatorActiveInput(_ active: Bool) {
        calculatorHasActiveInput = active
    }

    @objc private func handleWillResignActive() {
        // Clear a partial calculation before the system snapshots the app for the
        // switcher. An idle calculator is less suspicious than a black privacy cover.
        if screen == .calculator, calculatorHasActiveInput {
            calculatorHasActiveInput = false
            calculatorResetID = UUID()
        }
        if shouldApplyPrivacyCover {
            isCovered = true
            PrivacyShield.shared.show()
        }
        // Never leave the device at minimum brightness while the app is inactive, for
        // example behind a permission prompt, Control Center or the app switcher.
        restoreScreenBrightness()

        // Our own just-in-time TCC prompts, photo-deletion confirmation and Face ID sheets
        // make the app resign active. Keep the session alive for those short system sheets;
        // the privacy overlay above still hides any vault/camera content. Backgrounding /
        // locking always hard-locks.
        if SystemUIGuard.shared.isActive {
            return
        }
        // Handing an exported file to another app resigns active before backgrounding.
        // Dismiss the share sheet behind the calculator immediately so it can never float
        // over the calculator on return, while keeping only that archive alive for a short
        // grace period so the receiver can finish reading it.
        let activeShare = hasActiveShareSheet ? shareRequest : nil
        if let activeShare = activeShare {
            deferredShares[activeShare.id] = activeShare
        }
        hardLock(
            preservingActiveShare: false,
            delayedShareToCleanup: activeShare
        )
        if let activeShare = activeShare {
            scheduleDeferredShareCleanup(activeShare)
        }
    }

    @objc private func handleDidEnterBackground() {
        if shouldApplyPrivacyCover {
            isCovered = true
            PrivacyShield.shared.show()
        }
        let activeShare = hasActiveShareSheet ? shareRequest : nil
        if let activeShare = activeShare {
            deferredShares[activeShare.id] = activeShare
        }
        // Really entering the background must dismiss the share sheet so returning to the
        // app always shows a clean calculator. Keep the archive for a short grace period
        // so an external share target can finish reading it, then erase it in the
        // background task.
        // Only a real background/lock transition may terminate the process, and never
        // while an external share is still using the archive grace period.
        let allowExit = settings.terminateOnLock && activeShare == nil
        hardLock(
            preservingActiveShare: false,
            delayedShareToCleanup: activeShare,
            terminateAfterCleanup: allowExit
        )
        if let activeShare = activeShare {
            scheduleDeferredShareCleanup(activeShare)
        }
    }

    @objc private func handleProtectedDataUnavailable() {
        if shouldApplyPrivacyCover {
            isCovered = true
            PrivacyShield.shared.show()
        }
        // Device lock is an immediate-erase boundary: do not keep a deferred share archive
        // alive past protected-data loss. Erase deferred shares first so they cannot block
        // the post-save termination decision.
        deferredShares.removeAll()
        // Device lock is an immediate-erase boundary: hardLock clears the share request and
        // cancels the export right away, so an active share sheet must not block termination.
        let allowExit = settings.terminateOnLock
        if !allowExit {
            shouldTerminateAfterLockDrain = false
        }
        hardLock(terminateAfterCleanup: allowExit)
    }

    @objc private func handleDidBecomeActive() {
        // If the user returns before the save finishes, cancel any pending process exit.
        shouldTerminateAfterLockDrain = false
        isCovered = false
        // Hides the shield when capture is not active and re-shows it in one step when
        // capture is active in the vault, avoiding a visible flash on return.
        updateSceneCaptureState()
        // System prompts (photo deletion, camera permission, Face ID) can finish while the
        // app is still inactive. Show the held alert only now.
        if let pending = pendingAlertAfterActivation {
            pendingAlertAfterActivation = nil
            scheduleAlertDelivery(pending.alert, epoch: pending.epoch, screen: pending.screen)
        }
        // A guarded system sheet (for example the camera permission prompt) can keep the
        // camera screen alive while the app is inactive; dim again when it becomes active.
        if screen == .camera, !isStoppingCamera {
            dimScreenForCamera()
        }
    }

    /// Immediately hides the vault/camera behind the calculator, stops and saves any
    /// recording, destroys the camera session, cancels imports/exports and locks the vault.
    /// The vault master key is dropped only after camera saves/imports have drained, so a
    /// recording in progress is safely encrypted rather than lost. When
    /// `preservingActiveShare` is true, the finished export archive is retained only until
    /// the system share sheet completes and calls `finishShare(_:)`. When
    /// `delayedShareToCleanup` is supplied (backgrounding with an active share sheet), the
    /// sheet is dismissed immediately and only that export session is erased later by the
    /// scheduled background cleanup.
    private func hardLock(
        preservingActiveShare: Bool = false,
        delayedShareToCleanup: ExportShareRequest? = nil,
        terminateAfterCleanup: Bool = false
    ) {
        let keepActiveShare = preservingActiveShare && hasActiveShareSheet && delayedShareToCleanup == nil
        let deferExporterCleanup = delayedShareToCleanup != nil
        if terminateAfterCleanup {
            shouldTerminateAfterLockDrain = true
        } else if delayedShareToCleanup != nil {
            // An active share grace period genuinely blocks termination.
            shouldTerminateAfterLockDrain = false
        }

        SystemUIGuard.shared.cancelAll()
        unlockSessionID = UUID()
        unlockAttemptInFlight = false
        activeFaceIDRequestID = nil
        activeFaceIDContext?.invalidate()
        activeFaceIDContext = nil
        UIApplication.shared.isIdleTimerDisabled = false
        volumeMonitor.deactivate()
        restoreScreenBrightness()

        importTask?.cancel()
        importTask = nil
        alert = nil
        pendingAlertAfterActivation = nil
        if !keepActiveShare {
            shareRequest = nil
            exportProgress = nil
            if !deferExporterCleanup {
                exporter.cancelAndCleanup(excluding: deferredShareDirectories)
            }
        }
        categoryFocusRequest = nil
        importProgress = nil

        let cameraBusy = (screen == .camera) || cameraService.isBusy
        isStoppingCamera = false
        screen = .calculator
        calculatorHasActiveInput = false
        calculatorResetID = UUID()

        // A camera drain is already stopping/importing the recording. Reuse it so a
        // lock-screen transition (willResignActive then didEnterBackground) never starts a
        // second background task or invalidates the first drain's epoch.
        if var drain = cameraDrain {
            drain.preservingActiveShare = keepActiveShare
            drain.skipExporterCleanup = deferExporterCleanup
            if drain.epoch != vaultEpoch {
                // The vault was unlocked again while the previous drain was still stopping.
                // Start a fresh cleanup epoch for this lock so the stop callback releases the
                // new session instead of skipping cleanup and leaving the vault unlocked.
                let newEpoch = UUID()
                vaultEpoch = newEpoch
                drain.epoch = newEpoch
                drain.cleanupDone = false
                cameraDrain = drain
                if drain.backgroundTask == .invalid {
                    let task = beginCameraDrainBackgroundTask(drainID: drain.id)
                    cameraDrain?.backgroundTask = task
                }
                if cameraDrain?.cleanupDone == true {
                    // Expiration fired synchronously while `beginBackgroundTask` was returning.
                    endCameraDrainBackgroundTask()
                }
                terminateProcessIfRequested()
                return
            }
            cameraDrain = drain
            terminateProcessIfRequested()
            return
        }

        guard cameraBusy else {
            vaultEpoch = UUID()
            finishHardLockCleanup(
                preservingActiveShare: keepActiveShare,
                skipExporterCleanup: deferExporterCleanup
            )
            terminateProcessIfRequested()
            return
        }

        // Give the app extra execution time while the recording finishes writing and is
        // imported. If the device is locked, Data Protection may block the import; the raw
        // files stay under `.work/camera` and are recovered on the next unlock.
        vaultEpoch = UUID()
        let lockEpoch = vaultEpoch
        let drainID = UUID()
        cameraDrain = CameraDrainSession(
            id: drainID,
            epoch: lockEpoch,
            preservingActiveShare: keepActiveShare,
            skipExporterCleanup: deferExporterCleanup,
            cleanupDone: false
        )

        let task = beginCameraDrainBackgroundTask(drainID: drainID)
        cameraDrain?.backgroundTask = task
        if cameraDrain?.cleanupDone == true {
            // Expiration fired synchronously while `beginBackgroundTask` was returning.
            endCameraDrainBackgroundTask()
        }

        cameraService.stopAndTeardown(reason: .hardLock) { [weak self] in
            DispatchQueue.main.async {
                self?.completeCameraDrain(drainID: drainID)
            }
        }
    }

    private func beginCameraDrainBackgroundTask(drainID: UUID) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: "VaultCameraDrain") { [weak self] in
            guard let self = self else { return }
            if Thread.isMainThread {
                self.handleCameraDrainExpiration(drainID: drainID)
            } else {
                DispatchQueue.main.async { [weak self] in
                    self?.handleCameraDrainExpiration(drainID: drainID)
                }
            }
        }
    }

    private func finishHardLockCleanup(preservingActiveShare: Bool = false, skipExporterCleanup: Bool = false) {
        let activePaths = repository.currentPaths()
        repository.lock()
        SecureFileStore.removeContents(of: paths.viewerTempDirectory)
        SecureFileStore.removeContents(of: paths.stagingDirectory)
        if activePaths.root != paths.root {
            SecureFileStore.removeContents(of: activePaths.viewerTempDirectory)
            SecureFileStore.removeContents(of: activePaths.stagingDirectory)
        }
        if !preservingActiveShare && !skipExporterCleanup {
            exporter.cancelAndCleanup(excluding: deferredShareDirectories)
            exporter.cleanupIdleTempDirectories(excluding: deferredShareDirectories)
        }
        repository.cleanupTransientDirectories()
        currentProfile = .primary
        cameraService.updatePaths(VaultPaths(profile: .primary))
    }

    /// Called from the background-task expiration handler. Releases the master key and
    /// cleans temporary data even if the recording still has not finished sealing. Raw
    /// files remain in `.work/camera` for recovery on the next unlock. The session stays
    /// alive until `stopAndTeardown` finishes so a duplicate drain is never started, but
    /// cleanup is not repeated when the stop callback arrives.
    private func handleCameraDrainExpiration(drainID: UUID) {
        guard var drain = cameraDrain, drain.id == drainID, !drain.cleanupDone else { return }
        drain.cleanupDone = true
        cameraDrain = drain
        if vaultEpoch == drain.epoch {
            finishHardLockCleanup(
                preservingActiveShare: drain.preservingActiveShare,
                skipExporterCleanup: drain.skipExporterCleanup
            )
        }
        endCameraDrainBackgroundTask()
        terminateProcessIfRequested()
    }

    private func completeCameraDrain(drainID: UUID) {
        guard let drain = cameraDrain, drain.id == drainID else {
            terminateProcessIfRequested()
            return
        }
        if !drain.cleanupDone, vaultEpoch == drain.epoch {
            finishHardLockCleanup(
                preservingActiveShare: drain.preservingActiveShare,
                skipExporterCleanup: drain.skipExporterCleanup
            )
        }
        // CameraService is idle now. If the expiration path already ran cleanup while the
        // camera was still stopping, or another vault was unlocked during teardown, point
        // the idle camera at the currently active profile.
        cameraService.updatePaths(VaultPaths(profile: currentProfile))
        endCameraDrainBackgroundTask()
        if cameraDrain?.id == drainID {
            cameraDrain = nil
        }
        // If the user unlocked while the previous camera drain was still running, recover
        // any raw camera files left by an import failure now that the camera is idle.
        if screen == .vault, !cameraService.isBusy {
            repository.recoverPendingWorkingFiles()
        }
        terminateProcessIfRequested()
    }

    private func endCameraDrainBackgroundTask() {
        guard var drain = cameraDrain, drain.backgroundTask != .invalid else { return }
        let task = drain.backgroundTask
        drain.backgroundTask = .invalid
        cameraDrain = drain
        UIApplication.shared.endBackgroundTask(task)
    }

    /// Terminates the process only after the camera drain, vault lock, deferred-share
    /// cleanup and background-state checks all pass. Off by default; self-signed and
    /// enterprise builds may enable it, while App Store builds should keep it disabled.
    /// Expiry cleanup releases keys immediately, but exit still waits for the camera writer
    /// to stop so a raw `.work/camera` file can be recovered on the next unlock.
    private func terminateProcessIfRequested() {
        guard shouldTerminateAfterLockDrain else { return }
        let drainIncomplete = cameraDrain.map { !$0.cleanupDone } ?? false
        guard UIApplication.shared.applicationState == .background,
              screen == .calculator,
              !drainIncomplete,
              !cameraService.isBusy,
              deferredShares.isEmpty else { return }
        guard !isTerminationScheduled else { return }
        isTerminationScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self = self else { return }
            self.isTerminationScheduled = false
            let drainIncomplete = self.cameraDrain.map { !$0.cleanupDone } ?? false
            guard self.shouldTerminateAfterLockDrain,
                  self.settings.terminateOnLock,
                  UIApplication.shared.applicationState == .background,
                  self.screen == .calculator,
                  !drainIncomplete,
                  !self.cameraService.isBusy,
                  self.deferredShares.isEmpty else { return }
            self.shouldTerminateAfterLockDrain = false
            // Erase remaining temporary export data synchronously before exiting when the
            // exporter is idle (an aborted async cleanup may still be queued). An active
            // export stays protected by `.complete` protection and is purged on the next
            // cold launch, so it never delays the opt-in exit.
            if !self.exporter.hasActiveExport {
                SecureFileStore.removeContents(of: self.paths.exportTempDirectory)
                SecureFileStore.removeContents(of: VaultPaths(profile: .decoy).exportTempDirectory)
            }
            // Self-signed / enterprise builds only. App Store builds should keep the
            // "terminateOnLock" setting off.
            exit(0)
        }
    }

    private func scheduleDeferredShareCleanup(_ share: ExportShareRequest) {
        let cleanup = DeferredShareCleanup { [weak self] immediate, completion in
            guard let self = self else {
                completion()
                return
            }
            if immediate {
                // Expiration handler path: delete synchronously on the calling thread so the
                // background task can end at once, then update main-thread state on main.
                self.exporter.cleanupSynchronously(share: share)
                completion()
                DispatchQueue.main.async { [weak self] in
                    self?.deferredShares.removeValue(forKey: share.id)
                    self?.terminateProcessIfRequested()
                }
            } else {
                DispatchQueue.main.async { [weak self] in
                    guard let self = self else {
                        completion()
                        return
                    }
                    self.deferredShares.removeValue(forKey: share.id)
                    self.exporter.cleanup(share: share) {
                        completion()
                        self.terminateProcessIfRequested()
                    }
                }
            }
        }
        cleanup.start()
    }

    // MARK: - Camera

    /// iOS 26+ delivers hardware camera-button presses through AVKit's
    /// `onCameraCaptureEvent` (with the default shutter sound disabled), so the hidden
    /// volume-slider workaround is only used on older systems.
    static var usesSystemCaptureEvents: Bool {
        if #available(iOS 26.0, *) { return true }
        return false
    }

    /// Single entry point for hardware photo-button presses, shared by the legacy
    /// `VolumeButtonMonitor` path and the iOS 26+ `onCameraCaptureEvent` path.
    func handleHardwareCapture() {
        guard screen == .camera, !isStoppingCamera else { return }
        cameraService.capturePhoto()
    }

    /// Opens the discreet camera from the calculator. While the vault is locked, finished
    /// captures are sealed with the primary vault's blind-capture public key and imported
    /// into the vault on the next primary unlock.
    func enterCamera() {
        guard screen == .calculator, !isStoppingCamera else { return }
        guard !cameraService.isBusy else {
            // Never show camera-related text on the calculator disguise screen.
            return
        }

        alert = nil
        shareRequest = nil
        cameraSessionProfile = currentProfile
        cameraService.updatePaths(VaultPaths(profile: currentProfile))
        screen = .camera
        isStoppingCamera = false
        UIApplication.shared.isIdleTimerDisabled = true
        dimScreenForCamera()
        if !Self.usesSystemCaptureEvents {
            volumeMonitor.activate { [weak self] in
                self?.handleHardwareCapture()
            }
        }

        cameraService.start(
            configuration: settings.cameraConfiguration,
            selectedLenses: settings.selectedLenses
        ) { [weak self] result in
            guard let self = self else { return }
            guard self.screen == .camera, !self.isStoppingCamera else {
                if self.screen != .camera, self.cameraService.isBusy {
                    self.cameraService.stopAndTeardown(reason: .userExit)
                }
                return
            }
            if case .failure(let error) = result {
                if case .cancelled = error { return }
                self.handleCameraError(error)
            }
        }
    }

    /// User-initiated exit (horizontal swipe or two-finger double tap). Stops and saves
    /// any recording through the camera-drain lock path, then locks the vault and returns
    /// to the calculator. The drain keeps the master key alive until pending files are
    /// encrypted, and background-task expiration still releases the vault if saving stalls.
    func exitCamera() {
        guard screen == .camera, !isStoppingCamera else { return }
        hardLock()
    }

    private var activeScreen: UIScreen? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first(where: { $0.activationState == .foregroundActive })?.screen
            ?? scenes.first?.screen
    }

    /// Blinds the interface: forces the display to its lowest brightness while the discreet
    /// camera is open, remembers the user's setting for `restoreScreenBrightness()`, and
    /// starts the lock that keeps system brightness changes from raising it again.
    private func dimScreenForCamera() {
        guard let screen = activeScreen else { return }
        if brightnessBeforeCamera == nil {
            brightnessBeforeCamera = screen.brightness
        }
        screen.brightness = 0.0
        startBrightnessLock()
    }

    /// Re-applies minimum brightness whenever the display brightness changes while the
    /// discreet camera is the visible, active screen. Only writes when the brightness has
    /// actually risen, so the resulting notification never loops.
    private func enforceCameraBrightness() {
        guard screen == .camera, !isStoppingCamera, brightnessBeforeCamera != nil else { return }
        guard UIApplication.shared.applicationState == .active else { return }
        guard let screen = activeScreen else { return }
        if screen.brightness > 0.001 {
            screen.brightness = 0.0
        }
    }

    private func startBrightnessLock() {
        guard brightnessLockTimer == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.enforceCameraBrightness()
        }
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .common)
        brightnessLockTimer = timer
    }

    private func stopBrightnessLock() {
        brightnessLockTimer?.invalidate()
        brightnessLockTimer = nil
    }

    @objc private func handleScreenBrightnessChanged() {
        if Thread.isMainThread {
            enforceCameraBrightness()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.enforceCameraBrightness()
            }
        }
    }

    /// Puts the display back to the brightness captured before the camera opened and
    /// releases the brightness lock.
    private func restoreScreenBrightness() {
        stopBrightnessLock()
        guard let savedBrightness = brightnessBeforeCamera else { return }
        brightnessBeforeCamera = nil
        guard let screen = activeScreen else { return }
        screen.brightness = savedBrightness
    }

    private func handleCameraError(_ error: CameraError) {
        guard screen == .camera, !isStoppingCamera else { return }
        if case .cancelled = error { return }
        let message = error.errorDescription ?? "相机发生错误，请重试。"
        isStoppingCamera = true
        volumeMonitor.deactivate()
        let epoch = vaultEpoch

        cameraService.stopAndTeardown(reason: .userExit) { [weak self] in
            DispatchQueue.main.async {
                guard let self = self else { return }
                guard self.screen == .camera, self.vaultEpoch == epoch else { return }
                UIApplication.shared.isIdleTimerDisabled = false
                self.restoreScreenBrightness()
                self.isStoppingCamera = false
                self.calculatorHasActiveInput = false
                self.calculatorResetID = UUID()
                self.screen = .calculator
                // Never show camera-related text on the calculator disguise screen. The
                // message is held and shown on the next gallery unlock.
                self.pendingCameraErrorAlert = AppAlert(title: "拍摄已中断", message: message)
            }
        }
    }

    private func deliverCameraMedia(_ pending: PendingCameraMedia, completion: @escaping (CameraMediaDeliveryOutcome) -> Void) {
        let profile = cameraSessionProfile
        // If the user already unlocked a different vault profile while the old camera
        // session was draining, leave the raw file in its original `.work/camera` directory
        // for recovery on the next unlock of that profile instead of importing it elsewhere.
        guard currentProfile == profile else {
            if profile == .primary {
                // Another profile is unlocked while this primary capture drains. Seal it
                // instead of leaving plaintext; the next primary unlock recovers it.
                sealLockedCameraMedia(pending, completion: completion)
            } else {
                completion(.failed)
            }
            return
        }
        let lensTag = pending.lens?.shortTag
        let originalName = pending.fileURL.lastPathComponent
        repository.importFileAsync(
            sourceURL: pending.fileURL,
            originalName: originalName,
            mediaKind: pending.mediaType,
            source: .camera,
            folderID: nil,
            lensTag: lensTag,
            recordedAt: pending.recordedAt,
            liveVideoURL: pending.liveClipURL,
            expectedProfile: profile
        ) { result in
            switch result {
            case .success(let item):
                if pending.liveClipURL != nil, item.liveVideoFileName == nil {
                    // The photo is safely saved but the paired clip failed to encrypt.
                    // CameraService removes the raw photo and keeps the raw clip, so the
                    // next unlock can attach it to the imported photo.
                    completion(.savedWithoutLiveClip)
                } else {
                    completion(.saved)
                }
            case .failure(let error):
                if (error as? VaultRepositoryError) == .locked, profile == .primary {
                    // The vault is locked, so there is no master key. Seal the raw capture
                    // with the primary vault's blind-capture public key and remove the
                    // plaintext so nothing sensitive stays on disk until the next unlock.
                    self.sealLockedCameraMedia(pending, completion: completion)
                } else {
                    // Keep the raw file in `.work/camera` for recovery on the next unlock
                    // (for example Data Protection temporarily blocked the write).
                    completion(.failed)
                }
            }
        }
    }

    /// Seals a raw camera capture while the vault is locked, using the primary vault's
    /// blind-capture public key, and removes the plaintext source. On photo success but
    /// live-clip failure the photo is sealed and the raw clip stays for recovery.
    private func sealLockedCameraMedia(
        _ pending: PendingCameraMedia,
        completion: @escaping (CameraMediaDeliveryOutcome) -> Void
    ) {
        let photoURL = pending.fileURL
        let liveClipURL = pending.liveClipURL
        DispatchQueue.global(qos: .userInitiated).async {
            let photoSealed = BlindCaptureCrypto.sealAndRemoveOriginal(at: photoURL)
            var liveClipSealed = true
            if photoSealed, let liveClipURL = liveClipURL {
                liveClipSealed = BlindCaptureCrypto.sealAndRemoveOriginal(at: liveClipURL)
            }
            DispatchQueue.main.async {
                if photoSealed {
                    completion(liveClipSealed ? .sealedForRecovery : .savedWithoutLiveClip)
                } else {
                    completion(.failed)
                }
            }
        }
    }

    // MARK: - Export

    func startExport(plan: ExportPlan, format: ArchiveFormat, password: String?, stripMetadata: Bool) {
        guard screen == .vault, exportProgress == nil, shareRequest == nil else { return }
        let epoch = vaultEpoch
        let profile = currentProfile
        let isPlain = password == nil
        exportCancelled = false
        exportProgress = ExportProgressInfo(
            fraction: 0.0,
            message: isPlain ? "正在准备导出…" : "正在准备加密导出…",
            isPlain: isPlain
        )

        exporter.export(
            plan: plan,
            format: format,
            password: password,
            exportTempDirectory: VaultPaths(profile: profile).exportTempDirectory,
            stripPhotoMetadata: stripMetadata,
            decryptItem: { [weak self] item, encryptedFileNameOverride, destinationURL in
                guard let self = self else {
                    throw VaultRepositoryError.locked
                }
                try self.repository.decryptItem(item, encryptedFileName: encryptedFileNameOverride, to: destinationURL)
            },
            progress: { [weak self] fraction, message in
                guard let self = self, self.vaultEpoch == epoch, self.exportProgress != nil else { return }
                self.exportProgress = ExportProgressInfo(fraction: fraction, message: message, isPlain: isPlain)
            },
            completion: { [weak self] result in
                guard let self = self else {
                    if case .success(let request) = result {
                        ArchiveExporter.cleanupOrphanedSession(at: request.sessionDirectory)
                    }
                    return
                }
                guard self.vaultEpoch == epoch else {
                    if case .success(let request) = result {
                        self.exporter.cleanup(share: request)
                    }
                    return
                }
                if self.exportCancelled {
                    self.exportCancelled = false
                    self.exportProgress = nil
                    if case .success(let request) = result {
                        self.exporter.cleanup(share: request)
                    }
                    return
                }
                self.exportProgress = nil
                switch result {
                case .success(let request):
                    self.shareRequest = request
                case .failure(let error):
                    if let exportError = error as? ArchiveExportError, exportError.isCancellation {
                        return
                    }
                    self.alert = AppAlert(
                        title: "导出失败",
                        message: (error as? ArchiveExportError)?.errorDescription ?? error.localizedDescription
                    )
                }
            }
        )
    }

    /// Cancels an in-flight export. The exporter aborts 7z immediately, ZIP stops at its
    /// next entry check, and all temporary decrypted files are erased. The progress
    /// overlay stays visible until the worker confirms cancellation, so a new export can
    /// never race the exporter's busy guard.
    func cancelExport() {
        guard exportProgress != nil, !exportCancelled else { return }
        exportCancelled = true
        if let progress = exportProgress {
            exportProgress = ExportProgressInfo(
                fraction: progress.fraction,
                message: "正在取消导出…",
                isPlain: progress.isPlain
            )
        }
        exporter.cancelAndCleanup(excluding: deferredShareDirectories)
    }

    /// Called both by the share sheet completion handler and when the sheet disappears.
    /// Idempotent: removes the whole export session (archive included) and clears the request.
    /// If backgrounding already scheduled a deferred cleanup for this session, leave the
    /// archive in place for that grace period instead of deleting it early.
    func finishShare(_ request: ExportShareRequest) {
        if shareRequest?.id == request.id {
            shareRequest = nil
        }
        guard deferredShares[request.id] == nil else { return }
        exporter.cleanup(share: request)
    }

    // MARK: - Photo library import

    func startPhotoImport(results: [PHPickerResult]) {
        guard screen == .vault, importTask == nil, !results.isEmpty else { return }
        let epoch = vaultEpoch
        importProgress = ImportProgressInfo(fraction: 0.0, message: "准备导入相册项目…")

        importTask = Task { [weak self] in
            guard let self = self else { return }
            let summary = await PhotoLibraryImportService.importResults(
                results,
                repository: self.repository
            ) { [weak self] fraction, message in
                guard let self = self, self.vaultEpoch == epoch, self.importProgress != nil else { return }
                self.importProgress = ImportProgressInfo(fraction: fraction, message: message)
            }
            await MainActor.run { [weak self] in
                guard let self = self, self.vaultEpoch == epoch else { return }
                self.importTask = nil
                self.importProgress = nil
                self.finishPhotoImport(summary)
            }
        }
    }

    private func finishPhotoImport(_ summary: PhotoImportSummary) {
        let importedCount = summary.importedItems.count
        guard importedCount > 0 else {
            let message = summary.failedCount > 0
                ? "没有项目成功导入（\(summary.failedCount) 个读取或加密失败），原文件未被改动。"
                : "没有可导入的项目，原文件未被改动。"
            alert = AppAlert(title: "导入失败", message: message)
            return
        }

        if let first = summary.importedItems.first {
            categoryFocusRequest = CategoryFocusRequest(category: first.category)
        }

        var message = "已成功加密导入 \(importedCount) 个项目，可在图库对应分类中查看。"
        if summary.failedCount > 0 {
            message += "\n另有 \(summary.failedCount) 个项目未能导入，其原文件未被改动。"
        }
        if summary.partialLiveFailureCount > 0 {
            message += "\n另有 \(summary.partialLiveFailureCount) 张实况照片仅保存了静态图（动态部分加密失败），已自动保留其在系统相册中的原文件。"
        }

        if summary.assetIdentifiers.isEmpty {
            message += "\n未获得可删除的相册标识，原文件仍保留在系统相册中。"
            alert = AppAlert(title: "导入完成", message: message)
            return
        }

        let identifiers = summary.assetIdentifiers
        message += "\n\n是否删除系统相册中的原文件？删除时系统会再次请求确认，删除后无法恢复；已导入的加密副本不受影响。"
        alert = AppAlert(
            title: "导入完成",
            message: message,
            primaryTitle: "删除原文件",
            primaryAction: { [weak self] in
                self?.deletePhotoLibraryAssets(identifiers: identifiers)
            },
            secondaryTitle: "保留原文件",
            isDestructive: true
        )
    }

    /// Closes an alert by itself after `autoDismissDelay`. Replacing or dismissing the
    /// alert cancels the timer.
    private func scheduleAlertAutoDismiss() {
        alertAutoDismissWorkItem?.cancel()
        alertAutoDismissWorkItem = nil
        guard let alert = alert, let delay = alert.autoDismissDelay else { return }
        let id = alert.id
        let work = DispatchWorkItem { [weak self] in
            guard let self = self, self.alert?.id == id else { return }
            self.alert = nil
        }
        alertAutoDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Shows an alert only after the app is active and any system sheet has finished
    /// closing. Completion handlers for system prompts (photo deletion, camera permission,
    /// Face ID) can run while the app is still inactive; an alert raised then has a dim,
    /// untappable button. While active, the short delay avoids racing a sheet's dismissal.
    func presentAlertWhenActive(_ newAlert: AppAlert) {
        let epoch = vaultEpoch
        let targetScreen = screen
        if UIApplication.shared.applicationState == .active {
            scheduleAlertDelivery(newAlert, epoch: epoch, screen: targetScreen)
        } else {
            pendingAlertAfterActivation = (epoch, targetScreen, newAlert)
        }
    }

    /// Lets the system sheet finish its dismissal animation before showing the alert, if
    /// the session and screen are unchanged.
    private func scheduleAlertDelivery(_ newAlert: AppAlert, epoch: UUID, screen targetScreen: Screen) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            guard self.screen == targetScreen, self.vaultEpoch == epoch else { return }
            guard UIApplication.shared.applicationState == .active else {
                // Inactive again while waiting: hold the alert for the next activation.
                if self.pendingAlertAfterActivation == nil {
                    self.pendingAlertAfterActivation = (epoch, targetScreen, newAlert)
                }
                return
            }
            guard self.alert == nil else { return }
            self.alert = newAlert
        }
    }

    private func deletePhotoLibraryAssets(identifiers: [String]) {
        guard !identifiers.isEmpty else { return }
        let epoch = vaultEpoch
        // Covers both the read/write authorization prompt and the system's second
        // confirmation sheet for deletion; either one makes the app resign active.
        let token = SystemUIGuard.shared.begin()
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { [weak self] status in
            DispatchQueue.main.async {
                guard let self = self else {
                    SystemUIGuard.shared.end(token)
                    return
                }
                guard status == .authorized || status == .limited else {
                    SystemUIGuard.shared.end(token)
                    guard self.vaultEpoch == epoch else { return }
                    self.presentAlertWhenActive(AppAlert(
                        title: "无法删除原文件",
                        message: "未获得相册读写权限，系统相册中的原文件仍保留。已导入的加密副本不受影响。"
                    ))
                    return
                }
                self.performPhotoDeletion(identifiers: identifiers, guardToken: token, epoch: epoch)
            }
        }
    }

    private func performPhotoDeletion(identifiers: [String], guardToken: UUID, epoch: UUID) {
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: identifiers, options: nil)
        guard assets.count > 0 else {
            SystemUIGuard.shared.end(guardToken)
            if vaultEpoch == epoch {
                presentAlertWhenActive(AppAlert(title: "未找到原文件", message: "这些项目可能已从系统相册中删除。已导入的加密副本不受影响。"))
            }
            return
        }

        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.deleteAssets(assets as NSFastEnumeration)
        }, completionHandler: { [weak self] success, error in
            DispatchQueue.main.async {
                SystemUIGuard.shared.end(guardToken)
                guard let self = self, self.vaultEpoch == epoch else { return }
                let count = assets.count
                if success {
                    self.presentAlertWhenActive(AppAlert(
                        title: "已删除原文件",
                        message: "已从系统相册删除 \(count) 个原文件，加密图库中的副本保持不变。",
                        autoDismissDelay: 1.0
                    ))
                } else if let error = error {
                    let nsError = error as NSError
                    if nsError.domain == "PHPhotosErrorDomain" && nsError.code == 3072 {
                        self.presentAlertWhenActive(AppAlert(
                            title: "已取消删除",
                            message: "系统相册中的原文件未被删除，加密图库中的副本不受影响。"
                        ))
                    } else {
                        self.presentAlertWhenActive(AppAlert(
                            title: "无法删除原文件",
                            message: "系统未能删除相册原文件：\(error.localizedDescription)\n加密图库中的副本不受影响，你可以稍后在系统相册中手动删除。"
                        ))
                    }
                } else {
                    self.presentAlertWhenActive(AppAlert(
                        title: "已取消删除",
                        message: "系统相册中的原文件未被删除，加密图库中的副本不受影响。"
                    ))
                }
            }
        })
    }

    // MARK: - Document import

    func startDocumentImport(urls: [URL]) {
        guard screen == .vault, importTask == nil, !urls.isEmpty else { return }
        let epoch = vaultEpoch
        let initialPaths = repository.currentPaths()
        let profile = initialPaths.profile
        let stagingRoot = initialPaths.stagingDirectory
        importProgress = ImportProgressInfo(fraction: 0.0, message: "准备导入文件…")

        importTask = Task { [weak self] in
            guard let self = self else { return }
            var importedItems: [VaultItem] = []
            var originalURLs: [URL] = []
            var failedCount = 0
            let total = urls.count

            for (index, url) in urls.enumerated() {
                if Task.isCancelled { break }
                let base = Double(index) / Double(total)
                let step = 1.0 / Double(total)
                self.postDocumentImportProgress(epoch: epoch, fraction: base + step * 0.1, message: "正在读取第 \(index + 1)/\(total) 个文件…")

                let prepared: DocumentImportService.PreparedImport
                do {
                    prepared = try DocumentImportService.prepare(url: url, stagingRoot: stagingRoot)
                } catch {
                    failedCount += 1
                    self.postDocumentImportProgress(epoch: epoch, fraction: base + step, message: "第 \(index + 1)/\(total) 个文件读取失败，已跳过。")
                    continue
                }
                defer { DocumentImportService.cleanupStaging(for: prepared) }

                if Task.isCancelled { break }
                self.postDocumentImportProgress(epoch: epoch, fraction: base + step * 0.5, message: "正在加密保存“\(prepared.displayName)”…")
                // Files-app imports keep the capture time stored in their own metadata.
                let capturedAt = await MediaCaptureDateReader.captureDate(
                    for: prepared.stagedURL,
                    kind: prepared.kind
                )
                do {
                    let item: VaultItem = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VaultItem, Error>) in
                        self.repository.importFileAsync(
                            sourceURL: prepared.stagedURL,
                            originalName: prepared.displayName,
                            mediaKind: prepared.kind,
                            source: .fileImport,
                            folderID: nil,
                            lensTag: nil,
                            recordedAt: capturedAt ?? Date(),
                            expectedProfile: profile
                        ) { result in
                            continuation.resume(with: result)
                        }
                    }
                    importedItems.append(item)
                    originalURLs.append(prepared.originalURL)
                } catch {
                    failedCount += 1
                }
                self.postDocumentImportProgress(epoch: epoch, fraction: base + step, message: "已处理 \(index + 1)/\(total) 个文件")
            }

            let finalItems = importedItems
            let finalOriginalURLs = originalURLs
            let finalFailedCount = failedCount
            await MainActor.run { [weak self] in
                guard let self = self, self.vaultEpoch == epoch else { return }
                self.importTask = nil
                self.importProgress = nil
                self.finishDocumentImport(importedItems: finalItems, originalURLs: finalOriginalURLs, failedCount: finalFailedCount)
            }
        }
    }

    private func postDocumentImportProgress(epoch: UUID, fraction: Double?, message: String) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self, self.vaultEpoch == epoch, self.importProgress != nil else { return }
            self.importProgress = ImportProgressInfo(fraction: fraction, message: message)
        }
    }

    private func finishDocumentImport(importedItems: [VaultItem], originalURLs: [URL], failedCount: Int) {
        guard !importedItems.isEmpty else {
            let message = failedCount > 0
                ? "没有文件成功导入（\(failedCount) 个读取或加密失败），原文件未被改动。"
                : "没有可导入的文件，原文件未被改动。"
            alert = AppAlert(title: "导入失败", message: message)
            return
        }

        if let first = importedItems.first {
            categoryFocusRequest = CategoryFocusRequest(category: first.category)
        }

        var message = "已成功加密导入 \(importedItems.count) 个文件，并已按扩展名归入对应分类。"
        if failedCount > 0 {
            message += "\n另有 \(failedCount) 个文件未能导入，其原文件未被改动。"
        }

        guard !originalURLs.isEmpty else {
            alert = AppAlert(title: "导入完成", message: message)
            return
        }

        message += "\n\n是否尝试删除这些文件的原文件？仅当来源允许时才能自动删除；iCloud 云盘或只读位置可能因系统权限限制而失败。"
        alert = AppAlert(
            title: "导入完成",
            message: message,
            primaryTitle: "尝试删除原文件",
            primaryAction: { [weak self] in
                self?.attemptDeleteOriginalDocuments(originalURLs)
            },
            secondaryTitle: "保留原文件",
            isDestructive: true
        )
    }

    private func attemptDeleteOriginalDocuments(_ urls: [URL]) {
        let epoch = vaultEpoch
        Task.detached(priority: .userInitiated) { [weak self] in
            let fm = FileManager.default
            let coordinator = NSFileCoordinator(filePresenter: nil)
            var deletedCount = 0
            var missingCount = 0
            var failedCount = 0
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer {
                    if accessed { url.stopAccessingSecurityScopedResource() }
                }
                var coordinationError: NSError?
                var removeError: Error?
                var existed = false
                coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &coordinationError) { targetURL in
                    guard fm.fileExists(atPath: targetURL.path) else { return }
                    existed = true
                    do {
                        try fm.removeItem(at: targetURL)
                    } catch {
                        removeError = error
                    }
                }
                if !existed && coordinationError == nil && removeError == nil {
                    missingCount += 1
                } else if coordinationError != nil || removeError != nil {
                    failedCount += 1
                } else {
                    deletedCount += 1
                }
            }
            let deleted = deletedCount
            let missing = missingCount
            let failed = failedCount
            await MainActor.run { [weak self] in
                guard let self = self, self.vaultEpoch == epoch else { return }
                if failed == 0 && missing == 0 {
                    self.alert = AppAlert(
                        title: "已删除原文件",
                        message: "已删除 \(deleted) 个原文件。加密图库中的副本不受影响。"
                    )
                } else {
                    var parts: [String] = []
                    if deleted > 0 { parts.append("已删除 \(deleted) 个原文件。") }
                    if missing > 0 { parts.append("\(missing) 个原文件当前不在本地或无法确认存在，请前往“文件”App 检查。") }
                    if failed > 0 { parts.append("\(failed) 个原文件受系统权限限制无法删除，请前往“文件”App 手动删除。") }
                    self.alert = AppAlert(
                        title: deleted > 0 ? "部分原文件未删除" : "无法删除原文件",
                        message: parts.joined(separator: "\n\n")
                    )
                }
            }
        }
    }
}

/// Runs a one-shot cleanup after a short grace period while keeping a background task
/// alive until the session directory is actually deleted. The expiration handler performs
/// a synchronous cleanup and ends the task immediately if iOS needs the app to suspend
/// sooner; both paths are idempotent.
private final class DeferredShareCleanup {
    private let lock = NSLock()
    private var cleanupStarted = false
    private var taskEnded = false
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let cleanup: (_ immediate: Bool, _ completion: @escaping () -> Void) -> Void

    init(cleanup: @escaping (_ immediate: Bool, _ completion: @escaping () -> Void) -> Void) {
        self.cleanup = cleanup
    }

    func start() {
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "VaultShareCleanup") { [self] in
            runCleanup(immediate: true)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [self] in
            runCleanup(immediate: false)
        }
    }

    private func runCleanup(immediate: Bool) {
        lock.lock()
        let alreadyStarted = cleanupStarted
        if alreadyStarted && !immediate {
            lock.unlock()
            return
        }
        cleanupStarted = true
        lock.unlock()

        if immediate {
            // Expiration path: delete synchronously so the task can end before suspension.
            cleanup(true) { [weak self] in
                self?.endTask()
            }
        } else {
            cleanup(false) { [weak self] in
                self?.endTask()
            }
        }
    }

    private func endTask() {
        lock.lock()
        if taskEnded {
            lock.unlock()
            return
        }
        taskEnded = true
        let task = backgroundTask
        backgroundTask = .invalid
        lock.unlock()
        if task != .invalid {
            UIApplication.shared.endBackgroundTask(task)
        }
    }
}

// MARK: - Share cleanup helper for the deallocated/epoch-mismatch path

extension ArchiveExporter {
    /// Removes an export session directory if it lives under the exporter's temp root.
    /// Used only when the owning `AppModel` is already gone.
    static func cleanupOrphanedSession(at directory: URL) {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return }
        let roots = [VaultProfile.primary, VaultProfile.decoy].map { profile in
            support.appendingPathComponent(profile.rootDirectoryName, isDirectory: true)
                .appendingPathComponent("tmp", isDirectory: true)
                .appendingPathComponent("export", isDirectory: true)
        }
        guard roots.contains(where: { VaultPaths.isInside(directory, directory: $0) }) else { return }
        try? FileManager.default.removeItem(at: directory)
    }
}
