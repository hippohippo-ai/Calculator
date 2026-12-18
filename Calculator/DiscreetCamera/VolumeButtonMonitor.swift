import Foundation
import AVFoundation
import MediaPlayer
import UIKit

/// Detects hardware Volume Down presses through KVO on `AVAudioSession.outputVolume`
/// and solves the "zero-volume deadlock":
///
/// - On activation: if `outputVolume < 0.05`, a hidden `MPVolumeView` slider is used to
///   silently raise the system volume to `0.06`; otherwise the original non-zero volume
///   becomes the working volume.
/// - Volume DOWN transitions trigger `onVolumeDown` (debounced).
/// - After every trigger the volume is asynchronously reset to the working volume so the
///   next press always produces a decrease, no matter how many photos are taken.
/// - On deactivation the user's original system volume is restored.
///
/// All public methods and internal state are main-thread only. KVO callbacks are hopped
/// to the main queue before processing.
final class VolumeButtonMonitor {
    static let shared = VolumeButtonMonitor()

    private let audioSession = AVAudioSession.sharedInstance()
    private var volumeObservation: NSKeyValueObservation?
    private var routeChangeObserver: NSObjectProtocol?

    private(set) var isActive = false

    private var originalVolume: Float = 0.0
    private var workingVolume: Float = 0.06
    private var needsInitialRaise = false
    private var hasAppliedInitialRaise = false
    private var onVolumeDown: (() -> Void)?

    private weak var attachedVolumeView: MPVolumeView?
    private var activatedAudioSession = false
    private var previousCategory: AVAudioSession.Category?
    private var previousCategoryMode: AVAudioSession.Mode?
    private var previousCategoryOptions: AVAudioSession.CategoryOptions?
    private var lastObservedVolume: Float = 0.0
    private var lastKnownCategory: AVAudioSession.Category?
    private var lastTriggerAt = Date.distantPast
    private var suppressUntil = Date.distantPast
    private var activationEpoch = 0
    private var resetWorkItem: DispatchWorkItem?

    private let debounceInterval: TimeInterval = 0.38
    private let resetDelay: TimeInterval = 0.12
    private let silenceThreshold: Float = 0.05
    private let raisedWorkingVolume: Float = 0.06

    private init() {
        lastObservedVolume = audioSession.outputVolume
        volumeObservation = audioSession.observe(\.outputVolume, options: [.old, .new]) { [weak self] _, change in
            let newValue = change.newValue ?? AVAudioSession.sharedInstance().outputVolume
            let oldValue = change.oldValue
            DispatchQueue.main.async {
                self?.processVolumeChange(newValue: newValue, oldValue: oldValue)
            }
        }
        // Adding a microphone input switches the capture session to `.playAndRecord`
        // (usually after the initial activation guard has expired) and can briefly lower
        // outputVolume. Treat that route/category transition as baseline churn, not a press.
        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: audioSession,
            queue: .main
        ) { [weak self] _ in
            self?.handleRouteChange()
        }
    }

    deinit {
        volumeObservation?.invalidate()
        if let routeChangeObserver = routeChangeObserver {
            NotificationCenter.default.removeObserver(routeChangeObserver)
        }
    }

    // MARK: - View attachment

    /// Called from the hidden `MPVolumeView` host once it is in a window.
    func attach(volumeView: MPVolumeView) {
        attachedVolumeView = volumeView
        guard isActive, needsInitialRaise, !hasAppliedInitialRaise else { return }
        let epoch = activationEpoch
        setSystemVolume(workingVolume, retriesLeft: 8, epoch: epoch) { [weak self] in
            self?.hasAppliedInitialRaise = true
        }
    }

    // MARK: - Activation

    func activate(onVolumeDown: @escaping () -> Void) {
        if isActive {
            self.onVolumeDown = onVolumeDown
            return
        }
        activationEpoch += 1
        resetWorkItem?.cancel()
        resetWorkItem = nil

        self.onVolumeDown = onVolumeDown
        // Read the user's volume before touching the audio session so the value restored
        // on exit is always the real original volume.
        let currentVolume = audioSession.outputVolume
        originalVolume = currentVolume
        lastObservedVolume = currentVolume
        lastTriggerAt = .distantPast
        suppressUntil = .distantPast

        if currentVolume < silenceThreshold {
            workingVolume = raisedWorkingVolume
            needsInitialRaise = true
            hasAppliedInitialRaise = false
        } else {
            workingVolume = currentVolume
            needsInitialRaise = false
            hasAppliedInitialRaise = true
        }
        isActive = true

        // With no audio input (the default silent-video configuration) the audio session
        // is inactive, so hardware buttons adjust ringer volume and `outputVolume` KVO
        // never fires. A silent `.playback` + `.mixWithOthers` session routes the buttons
        // to media volume without interrupting other apps' audio, and the hidden
        // MPVolumeView suppresses the system volume HUD.
        activateAudioSessionIfNeeded()
        lastKnownCategory = audioSession.category

        if needsInitialRaise {
            let epoch = activationEpoch
            setSystemVolume(workingVolume, retriesLeft: 12, epoch: epoch) { [weak self] in
                self?.hasAppliedInitialRaise = true
            }
        }
    }

    /// Stops monitoring and restores the user's original system volume.
    func deactivate() {
        guard isActive else { return }
        isActive = false
        activationEpoch += 1
        resetWorkItem?.cancel()
        resetWorkItem = nil
        onVolumeDown = nil
        needsInitialRaise = false
        hasAppliedInitialRaise = false
        lastKnownCategory = nil

        let epoch = activationEpoch
        setSystemVolume(originalVolume, retriesLeft: 6, epoch: epoch)
        scheduleAudioSessionRelease(epoch: epoch)
    }

    // MARK: - Audio session routing

    private func activateAudioSessionIfNeeded() {
        guard !activatedAudioSession else { return }
        previousCategory = audioSession.category
        previousCategoryMode = audioSession.mode
        previousCategoryOptions = audioSession.categoryOptions
        do {
            try audioSession.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try audioSession.setActive(true)
            activatedAudioSession = true
            // Ignore any KVO churn caused by the category/activation change itself.
            suppressUntil = max(suppressUntil, Date().addingTimeInterval(0.35))
        } catch {
            activatedAudioSession = false
            previousCategory = nil
            previousCategoryMode = nil
            previousCategoryOptions = nil
        }
    }

    private func scheduleAudioSessionRelease(epoch: Int) {
        guard activatedAudioSession else { return }
        // Wait past the volume-restore retries and past camera teardown so a capture
        // session that added a microphone input is never stripped of its audio session
        // while it is still saving.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self = self, self.activationEpoch == epoch, !self.isActive else { return }
            self.releaseAudioSession()
        }
    }

    private func releaseAudioSession() {
        guard activatedAudioSession else { return }
        activatedAudioSession = false
        try? audioSession.setActive(false, options: [.notifyOthersOnDeactivation])
        // AVCaptureSession replaces the category with `.playAndRecord` when an audio input
        // is present; restore the app's previous category once capture is over.
        if let category = previousCategory {
            try? audioSession.setCategory(
                category,
                mode: previousCategoryMode ?? .default,
                options: previousCategoryOptions ?? []
            )
        }
        previousCategory = nil
        previousCategoryMode = nil
        previousCategoryOptions = nil
    }

    // MARK: - KVO processing

    private func handleRouteChange() {
        guard isActive else { return }
        lastObservedVolume = audioSession.outputVolume
        suppressUntil = max(suppressUntil, Date().addingTimeInterval(0.6))
    }

    private func processVolumeChange(newValue: Float, oldValue: Float?) {
        let previous = oldValue ?? lastObservedVolume
        lastObservedVolume = newValue
        guard isActive else {
            lastKnownCategory = audioSession.category
            return
        }

        let category = audioSession.category
        if let knownCategory = lastKnownCategory, knownCategory != category {
            lastKnownCategory = category
            suppressUntil = max(suppressUntil, Date().addingTimeInterval(0.6))
            return
        }
        lastKnownCategory = category

        let now = Date()
        guard now >= suppressUntil else { return }
        // Only a decrease means the Volume Down button was pressed. Programmatic resets
        // always raise the volume back to the working level, so they never qualify.
        guard newValue < previous - 0.01 else { return }
        guard now.timeIntervalSince(lastTriggerAt) >= debounceInterval else { return }

        lastTriggerAt = now
        onVolumeDown?()
        scheduleWorkingVolumeReset()
    }

    private func scheduleWorkingVolumeReset() {
        resetWorkItem?.cancel()
        let epoch = activationEpoch
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, self.isActive, self.activationEpoch == epoch else { return }
            self.setSystemVolume(self.workingVolume, retriesLeft: 10, epoch: epoch)
        }
        resetWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + resetDelay, execute: item)
    }

    // MARK: - MPVolumeView slider control

    private func setSystemVolume(
        _ value: Float,
        retriesLeft: Int,
        epoch: Int,
        onApplied: (() -> Void)? = nil
    ) {
        guard activationEpoch == epoch else { return }
        guard let slider = findSlider() else {
            if retriesLeft > 0 {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
                    self?.setSystemVolume(value, retriesLeft: retriesLeft - 1, epoch: epoch, onApplied: onApplied)
                }
            }
            return
        }
        suppressUntil = max(suppressUntil, Date().addingTimeInterval(0.35))
        slider.setValue(min(max(value, 0.0), 1.0), animated: false)
        slider.sendActions(for: .touchUpInside)
        onApplied?()
    }

    private func findSlider() -> UISlider? {
        guard let volumeView = attachedVolumeView else { return nil }
        return Self.firstSlider(in: volumeView)
    }

    private static func firstSlider(in view: UIView) -> UISlider? {
        if let slider = view as? UISlider {
            return slider
        }
        for subview in view.subviews {
            if let slider = firstSlider(in: subview) {
                return slider
            }
        }
        return nil
    }
}
