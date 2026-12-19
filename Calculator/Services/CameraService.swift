import Foundation
import AVFoundation
import UIKit
import Combine

enum CameraStopReason {
    case userExit
    case hardLock
}

/// Result of handing a finished camera file to the vault.
enum CameraMediaDeliveryOutcome {
    /// Media (and its paired Live clip, when any) is safely in the vault.
    case saved
    /// The still/video is saved, but the paired Live clip could not be encrypted. The raw
    /// clip stays in `.work/camera` for the next unlock to attach to the imported item.
    case savedWithoutLiveClip
    /// Media was sealed with the blind-capture public key while the vault was locked;
    /// the plaintext raw files were removed and the sealed copies are recovered on unlock.
    case sealedForRecovery
    /// Nothing was imported; raw files stay in `.work/camera` for recovery.
    case failed
}

/// Camera coordinator. All public methods must be called on the main thread.
///
/// State machine:
///   idle → starting → running → stopping → idle
///
/// - `start` resolves camera (and, only if enabled, microphone) permission just-in-time.
/// - A single lens uses `AVCaptureSession`; two lenses use `AVCaptureMultiCamSession`.
/// - Real system Live Photos and Apple ProRAW are captured through `AVCapturePhotoOutput`
///   only on a single lens and only when `isShutterSoundSuppressionSupported` is true on
///   every capture. Otherwise (dual lens, unsupported lens/region) photos stay on the
///   silent `AVCaptureVideoDataOutput` frame-grab pipeline and never touch `AVCapturePhotoOutput`.
/// - Each lens writes its own video file via `LensRecorder`.
/// - `stopAndTeardown` immediately stops recording (saving files), stops the capture session,
///   waits for in-flight photos/recording finishes and repository imports (`pendingSaveCount`),
///   then calls its completion. A hard lock can therefore safely call `repository.lock()`
///   inside the completion without losing a recording.
final class CameraService: ObservableObject {
    @Published private(set) var isReady = false
    @Published private(set) var isRecording = false
    /// Incremented on each accepted photo trigger; drives the optional indicator flash.
    @Published private(set) var capturePulse = 0

    /// Delivers a finished raw camera file to the vault. The callback reports whether the
    /// raw files can be removed, the raw Live clip must stay for recovery, or both must stay.
    var mediaDelivery: ((PendingCameraMedia, @escaping (CameraMediaDeliveryOutcome) -> Void) -> Void)?
    /// Fatal runtime errors after a successful start (session error, writer failure, etc.).
    var onError: ((CameraError) -> Void)?

    private enum CameraState {
        case idle
        case starting(runID: Int)
        case running(runID: Int)
        case stopping(runID: Int)
    }

    private enum RecordingOutcome {
        case failed(CameraError)
        case finished(Result<URL, CameraError>)
    }

    private let hardware: CameraHardwareService
    private var paths: VaultPaths
    private let sessionQueue = DispatchQueue(label: "com.discreetvault.camera.session", qos: .userInitiated)

    private var state: CameraState = .idle
    private var runCounter = 0
    private var pendingStartCompletion: ((Result<Void, CameraError>) -> Void)?
    private var buildInFlight = false
    private var sessionTearDownComplete = true

    private var session: AVCaptureSession?
    private var processors: [LensStreamProcessor] = []
    private var audioProcessor: AudioStreamProcessor?
    private var activeVideoOutputs: [AVCaptureVideoDataOutput] = []
    private var activeAudioOutput: AVCaptureAudioDataOutput?
    private var photoOutput: AVCapturePhotoOutput?
    private var photoMode: CameraPhotoCaptureMode = .standard
    /// Strong references to in-flight system photo delegates until they report completion.
    private var activePhotoCaptures: [Int64: SystemPhotoCaptureCoordinator] = [:]
    private var sessionStopInFlight = false

    private var currentConfiguration: CameraConfiguration?
    private var activeLenses: [CameraLens] = []
    private var firstFrameLenses = Set<CameraLens>()
    private var readyTimeoutWorkItem: DispatchWorkItem?

    /// Counts every photo encoding + recording attempt from request until its file has been
    /// encrypted into the vault (or its failure/import failure has been handled).
    private var pendingSaveCount = 0
    /// Lenses whose recording attempt has not yet produced its final outcome. Each attempt
    /// increments `pendingSaveCount` by one and resolves through `resolveRecordingStream`.
    private var recordingStreams = Set<CameraLens>()
    private var stopWaiters: [() -> Void] = []
    private var fileSerial = 0
    private var runtimeErrorObserver: NSObjectProtocol?
    private var interruptionObserver: NSObjectProtocol?

    init(hardware: CameraHardwareService, paths: VaultPaths) {
        self.hardware = hardware
        self.paths = paths
    }

    /// Switches the camera's working directory when the active vault profile changes.
    /// Only allowed while idle so an in-flight recording never changes destination.
    func updatePaths(_ newPaths: VaultPaths) {
        guard case .idle = state else { return }
        paths = newPaths
    }

    /// True while starting, running or draining. Used by `AppModel` to prevent a new
    /// camera start before the previous teardown (saves/imports) has fully completed.
    var isBusy: Bool {
        if case .idle = state { return false }
        return true
    }

    deinit {
        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    // MARK: - Start

    func start(
        configuration: CameraConfiguration,
        selectedLenses: [CameraLens],
        completion: @escaping (Result<Void, CameraError>) -> Void
    ) {
        guard case .idle = state else {
            completion(.failure(.notReady))
            return
        }
        let lenses = hardware.sanitizeSelection(selectedLenses)
        guard !lenses.isEmpty else {
            completion(.failure(.noCameraAvailable))
            return
        }
        guard let devices = hardware.devices(for: lenses), devices.count == lenses.count else {
            completion(.failure(lenses.count == 2 ? .multiCamUnsupported : .noCameraAvailable))
            return
        }

        runCounter += 1
        let runID = runCounter
        currentConfiguration = configuration
        activeLenses = lenses
        pendingStartCompletion = completion
        state = .starting(runID: runID)
        isReady = false
        isRecording = false
        buildInFlight = false
        sessionTearDownComplete = true
        pendingSaveCount = 0
        recordingStreams.removeAll()
        firstFrameLenses.removeAll()
        activePhotoCaptures.removeAll()
        sessionStopInFlight = false
        photoMode = .standard
        stopWaiters.removeAll()
        fileSerial = 0

        resolveCameraPermission { [weak self] granted in
            guard let self = self else { return }
            DispatchQueue.main.async {
                guard case .starting(let activeRun) = self.state, activeRun == runID else { return }
                guard granted else {
                    self.failStart(.permissionDenied, runID: runID)
                    return
                }
                self.resolveAudioPermission(enabled: configuration.recordAudio) { includeAudio in
                    DispatchQueue.main.async {
                        guard case .starting(let activeRun) = self.state, activeRun == runID else { return }
                        self.beginBuild(
                            runID: runID,
                            lenses: lenses,
                            devices: devices,
                            configuration: configuration,
                            includeAudio: includeAudio
                        )
                    }
                }
            }
        }
    }

    private func resolveCameraPermission(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            completion(true)
        case .notDetermined:
            // TCC alert makes the app resign active; the guard keeps our camera lifecycle alive
            // while the privacy overlay is shown for the duration of the system alert.
            let token = SystemUIGuard.shared.begin()
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    SystemUIGuard.shared.end(token)
                    completion(granted)
                }
            }
        default:
            completion(false)
        }
    }

    private func resolveAudioPermission(enabled: Bool, completion: @escaping (Bool) -> Void) {
        guard enabled else {
            completion(false)
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            let token = SystemUIGuard.shared.begin()
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    SystemUIGuard.shared.end(token)
                    completion(granted)
                }
            }
        default:
            // Denied/restricted microphone: continue with silent video.
            completion(false)
        }
    }

    private func beginBuild(
        runID: Int,
        lenses: [CameraLens],
        devices: [AVCaptureDevice],
        configuration: CameraConfiguration,
        includeAudio: Bool
    ) {
        var entries: [(lens: CameraLens, device: AVCaptureDevice)] = []
        for (index, lens) in lenses.enumerated() where index < devices.count {
            entries.append((lens: lens, device: devices[index]))
        }
        buildInFlight = true
        sessionQueue.async { [weak self] in
            let result: Result<BuiltCameraSession, CameraError>
            do {
                let built = try CameraSessionBuilder.build(
                    deviceEntries: entries,
                    configuration: configuration,
                    includeAudio: includeAudio
                )
                result = .success(built)
            } catch let error as CameraError {
                result = .failure(error)
            } catch {
                result = .failure(.configurationFailed(error.localizedDescription))
            }
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.buildInFlight = false
                self.handleBuildResult(result, runID: runID)
            }
        }
    }

    private func handleBuildResult(_ result: Result<BuiltCameraSession, CameraError>, runID: Int) {
        switch state {
        case .starting(let active) where active == runID:
            switch result {
            case .success(let built):
                install(built: built, runID: runID)
            case .failure(let error):
                failStart(error, runID: runID)
            }
        case .stopping(let active) where active == runID:
            // Teardown was requested while building. Never start this session.
            if case .success(let built) = result {
                discardUnstartedSession(built)
            }
            markSessionStopped(runID: runID)
        default:
            if case .success(let built) = result {
                discardUnstartedSession(built)
            }
        }
    }

    private func discardUnstartedSession(_ built: BuiltCameraSession) {
        for stream in built.streams {
            stream.videoOutput.setSampleBufferDelegate(nil, queue: nil)
        }
        built.audio?.audioOutput.setSampleBufferDelegate(nil, queue: nil)
    }

    private func install(built: BuiltCameraSession, runID: Int) {
        var newProcessors: [LensStreamProcessor] = []
        for stream in built.streams {
            let processor = LensStreamProcessor(lens: stream.lens)
            let lens = stream.lens
            processor.onFirstFrame = { [weak self] in
                self?.handleFirstFrame(lens: lens, runID: runID)
            }
            processor.onStreamFailure = { [weak self] error in
                self?.handleStreamFailure(error, runID: runID)
            }
            processor.onRecordingStartFailed = { [weak self] error in
                self?.resolveRecordingStream(lens: lens, outcome: .failed(error), runID: runID)
            }
            processor.onRecordingFinished = { [weak self] result in
                self?.resolveRecordingStream(lens: lens, outcome: .finished(result), runID: runID)
            }
            newProcessors.append(processor)
        }

        let newAudioProcessor: AudioStreamProcessor?
        if let audio = built.audio {
            let processor = AudioStreamProcessor()
            processor.setTargets(newProcessors)
            audio.audioOutput.setSampleBufferDelegate(processor, queue: processor.queue)
            newAudioProcessor = processor
        } else {
            newAudioProcessor = nil
        }

        for (stream, processor) in zip(built.streams, newProcessors) {
            stream.videoOutput.setSampleBufferDelegate(processor, queue: processor.queue)
        }

        self.session = built.session
        self.processors = newProcessors
        self.audioProcessor = newAudioProcessor
        self.activeVideoOutputs = built.streams.map { $0.videoOutput }
        self.activeAudioOutput = built.audio?.audioOutput
        self.photoOutput = built.photoOutput
        self.photoMode = built.photoMode
        self.activePhotoCaptures.removeAll()
        self.sessionStopInFlight = false
        self.sessionTearDownComplete = false
        self.firstFrameLenses.removeAll()

        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
            runtimeErrorObserver = nil
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
        let session = built.session
        runtimeErrorObserver = NotificationCenter.default.addObserver(
            forName: .AVCaptureSessionRuntimeError,
            object: session,
            queue: .main
        ) { [weak self] notification in
            guard let self = self, case .running(let activeRun) = self.state, activeRun == runID else { return }
            let nsError = notification.userInfo?[AVCaptureSessionErrorKey] as? NSError
            let detail = nsError?.localizedDescription ?? "相机会话运行时错误。"
            self.onError?(.configurationFailed(detail))
        }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVCaptureSession.wasInterruptedNotification,
            object: session,
            queue: .main
        ) { [weak self] _ in
            guard let self = self, case .running(let activeRun) = self.state, activeRun == runID else { return }
            self.onError?(.sessionInterrupted)
        }

        sessionQueue.async { [weak self] in
            session.startRunning()
            DispatchQueue.main.async {
                self?.handleSessionStartFinished(runID: runID, session: session)
            }
        }
    }

    private func handleSessionStartFinished(runID: Int, session: AVCaptureSession) {
        guard case .starting(let active) = state, active == runID else {
            // Teardown was requested while `startRunning` was in flight; the stop block queued
            // on `sessionQueue` after it stops the session and finalizes teardown.
            return
        }
        guard session.isRunning else {
            failStart(.configurationFailed("相机会话未能启动，请稍后重试。"), runID: runID)
            return
        }
        if let multi = session as? AVCaptureMultiCamSession {
            if multi.hardwareCost > 1.0 || multi.systemPressureCost > 1.0 {
                failStart(.hardwareCostExceeded, runID: runID)
                return
            }
        }
        state = .running(runID: runID)
        let completion = pendingStartCompletion
        pendingStartCompletion = nil
        completion?(.success(Void()))
        scheduleReadyTimeout(runID: runID)
    }

    private func failStart(_ error: CameraError, runID: Int) {
        guard case .starting(let active) = state, active == runID else { return }
        let completion = pendingStartCompletion
        pendingStartCompletion = nil
        cancelReadyTimeout()
        isReady = false

        if session != nil, !sessionTearDownComplete {
            state = .stopping(runID: runID)
            requestStopSessionResources(runID: runID)
            completion?(.failure(error))
            return
        }

        // Permission denied or session build failed before any session resource existed.
        state = .idle
        clearRunState()
        completion?(.failure(error))
    }

    // MARK: - Stop / lock

    /// Stops recording (saving files), destroys the capture session, waits for every
    /// in-flight photo/recording delivery to finish, then calls `completion` on main.
    func stopAndTeardown(reason: CameraStopReason = .userExit, completion: (() -> Void)? = nil) {
        if case .idle = state {
            if let completion = completion {
                DispatchQueue.main.async { completion() }
            }
            return
        }
        if let completion = completion {
            stopWaiters.append(completion)
        }
        switch state {
        case .idle:
            return
        case .stopping:
            return
        case .starting(let runID), .running(let runID):
            state = .stopping(runID: runID)
            if let pending = pendingStartCompletion {
                pendingStartCompletion = nil
                pending(.failure(.cancelled))
            }
            cancelReadyTimeout()
            isReady = false

            // Finish any recording so files are flushed and delivered to the vault.
            stopRecordingInternal(triggerHaptic: false)
            // Flush in-flight Live companion clips so their pending photos can finish.
            for processor in processors {
                processor.finishLiveCaptureForTeardown()
            }

            if buildInFlight {
                // `handleBuildResult` will discard the unstarted session and mark it stopped.
            } else if session != nil, !sessionTearDownComplete {
                requestStopSessionResources(runID: runID)
            } else {
                sessionTearDownComplete = true
            }
            tryFinishStop(runID: runID)
        }
    }

    /// Stops the capture session unless a system photo capture is still in flight. Stopping
    /// `AVCapturePhotoOutput` mid-capture can abort a real Live Photo or ProRAW request, so
    /// the delegate completion callback retries this once the capture finishes.
    private func requestStopSessionResources(runID: Int) {
        guard let session = session, !sessionTearDownComplete, !sessionStopInFlight else { return }
        guard activePhotoCaptures.isEmpty else { return }
        sessionStopInFlight = true
        stopSessionResources(runID: runID, session: session)
    }

    private func stopSessionResources(runID: Int, session: AVCaptureSession) {
        audioProcessor?.setForwarding(false)
        let outputs = activeVideoOutputs
        let audioOutput = activeAudioOutput
        sessionQueue.async { [weak self] in
            for output in outputs {
                output.setSampleBufferDelegate(nil, queue: nil)
            }
            audioOutput?.setSampleBufferDelegate(nil, queue: nil)
            if session.isRunning {
                session.stopRunning()
            }
            DispatchQueue.main.async {
                self?.markSessionStopped(runID: runID)
            }
        }
    }

    private func markSessionStopped(runID: Int) {
        guard case .stopping(let active) = state, active == runID else { return }
        sessionStopInFlight = false
        sessionTearDownComplete = true
        tryFinishStop(runID: runID)
    }

    private func tryFinishStop(runID: Int) {
        guard case .stopping(let active) = state, active == runID else { return }
        guard sessionTearDownComplete, !buildInFlight, pendingSaveCount == 0 else { return }

        let waiters = stopWaiters
        stopWaiters.removeAll()
        audioProcessor?.stopForwarding()
        clearRunState()
        state = .idle
        DispatchQueue.main.async {
            for waiter in waiters {
                waiter()
            }
        }
    }

    private func clearRunState() {
        cancelReadyTimeout()
        isReady = false
        isRecording = false
        session = nil
        processors = []
        audioProcessor = nil
        activeVideoOutputs = []
        activeAudioOutput = nil
        photoOutput = nil
        photoMode = .standard
        activePhotoCaptures.removeAll()
        sessionStopInFlight = false
        pendingStartCompletion = nil
        recordingStreams.removeAll()
        firstFrameLenses.removeAll()
        currentConfiguration = nil
        activeLenses = []
        sessionTearDownComplete = true
        buildInFlight = false
        pendingSaveCount = 0
        if let observer = runtimeErrorObserver {
            NotificationCenter.default.removeObserver(observer)
            runtimeErrorObserver = nil
        }
        if let observer = interruptionObserver {
            NotificationCenter.default.removeObserver(observer)
            interruptionObserver = nil
        }
    }

    // MARK: - Readiness

    private func scheduleReadyTimeout(runID: Int) {
        cancelReadyTimeout()
        let item = DispatchWorkItem { [weak self] in
            guard let self = self, case .running(let active) = self.state, active == runID else { return }
            self.markReady(runID: runID)
        }
        readyTimeoutWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    private func cancelReadyTimeout() {
        readyTimeoutWorkItem?.cancel()
        readyTimeoutWorkItem = nil
    }

    private func markReady(runID: Int) {
        guard case .running(let active) = state, active == runID, !isReady else { return }
        isReady = true
        cancelReadyTimeout()
    }

    private func handleFirstFrame(lens: CameraLens, runID: Int) {
        guard case .running(let active) = state, active == runID else { return }
        firstFrameLenses.insert(lens)
        if firstFrameLenses.count >= max(1, processors.count) {
            markReady(runID: runID)
        }
    }

    // MARK: - Runtime errors

    private func handleStreamFailure(_ error: CameraError, runID: Int) {
        guard case .running(let active) = state, active == runID else { return }
        onError?(error)
    }

    // MARK: - Photo

    func capturePhoto() {
        guard case .running(let runID) = state, isReady, !processors.isEmpty, let config = currentConfiguration else {
            return
        }
        if photoMode.isSystemCapture {
            if captureSystemPhoto(runID: runID, configuration: config) {
                capturePulse += 1
                if config.hapticsEnabled {
                    CameraFeedback.photoCaptured()
                }
            }
            return
        }
        let now = Date()
        let currentProcessors = processors
        var remaining = currentProcessors.count
        var successCount = 0
        var lastFailure: CameraError?

        let mode = photoMode
        let usesLiveClip = mode == .legacyLiveClip
        for processor in currentProcessors {
            fileSerial += 1
            let base = FileNames.cameraBaseName(mediaType: .photo, lens: processor.lens, sequence: fileSerial, date: now)
            let outputURL = paths.cameraWorkDirectory.appendingPathComponent("\(base).\(mode.photoFileExtension(for: config))")
            let liveClipURL = usesLiveClip
                ? paths.cameraWorkDirectory.appendingPathComponent("\(base)_Live.mp4")
                : nil
            // Count from request until encoding + delivery has finished so teardown never
            // completes while a photo is still being written.
            pendingSaveCount += 1
            processor.capturePhoto(
                to: outputURL,
                format: config.photoFormat,
                quality: config.photoQuality,
                lossless: mode == .legacyLosslessTIFF,
                liveClipURL: liveClipURL,
                codec: config.codec
            ) { [weak self] result in
                guard let self = self else { return }
                switch result {
                case .success(let pending):
                    successCount += 1
                    self.deliverPending(pending)
                case .failure(let error):
                    lastFailure = error
                    self.finishPendingSave()
                }
                remaining -= 1
                // A tap that arrives just before the first frame is available is a harmless
                // "not ready" miss, not a fatal camera error. Real encoding failures still
                // terminate the session with a message.
                if remaining == 0, successCount == 0, let failure = lastFailure, failure != .notReady,
                   case .running(let active) = self.state, active == runID {
                    self.onError?(.photoFailed)
                }
            }
        }

        // Only give shutter feedback once at least one lens has delivered a frame; taps
        // before the first frame fail with .notReady and should not look like a capture.
        guard !firstFrameLenses.isEmpty else { return }
        capturePulse += 1
        if config.hapticsEnabled {
            CameraFeedback.photoCaptured()
        }
    }

    /// Starts one real system photo capture (single lens only). Returns false when the
    /// strict-silence gate or required system format is unavailable, without ever calling
    /// `capturePhoto(with:delegate:)` in an unverified silent state.
    private func captureSystemPhoto(runID: Int, configuration: CameraConfiguration) -> Bool {
        guard case .running(let activeRun) = state, activeRun == runID,
              let photoOutput = photoOutput,
              let lens = processors.first?.lens else {
            return false
        }
        let mode = photoMode
        guard mode.isSystemCapture else { return false }

        // Final strict-silence gate at capture time. If suppression cannot be guaranteed,
        // abort instead of risking a shutter sound.
        guard photoOutput.isShutterSoundSuppressionSupported else {
            onError?(.configurationFailed("当前环境无法确认系统快门静音，已取消系统格式拍照。"))
            return false
        }

        let now = Date()
        fileSerial += 1
        let base = FileNames.cameraBaseName(mediaType: .photo, lens: lens, sequence: fileSerial, date: now)
        let outputURL = paths.cameraWorkDirectory.appendingPathComponent("\(base).\(mode.photoFileExtension(for: configuration))")

        let photoSettings: AVCapturePhotoSettings
        var liveMovieURL: URL?
        switch mode {
        case .systemLivePhoto:
            let codec: AVVideoCodecType = configuration.photoFormat == .heic ? .hevc : .jpeg
            guard photoOutput.availablePhotoCodecTypes.contains(codec) else {
                onError?(.photoFailed)
                return false
            }
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: codec])
            let movieURL = paths.cameraWorkDirectory.appendingPathComponent("\(base)_Live.mov")
            settings.livePhotoMovieFileURL = movieURL
            settings.photoQualityPrioritization = .quality
            liveMovieURL = movieURL
            photoSettings = settings
        case .appleProRAW:
            guard let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first(where: {
                AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
            }) else {
                onError?(.photoFailed)
                return false
            }
            let settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
            settings.photoQualityPrioritization = .quality
            photoSettings = settings
        default:
            return false
        }

        // Flash defaults to off and the torch is forced off. Suppression is explicitly
        // enabled for every request because the output reported support above.
        photoSettings.isShutterSoundSuppressionEnabled = true
        photoSettings.flashMode = .off
        let dimensions = photoOutput.maxPhotoDimensions
        if dimensions.width > 0, dimensions.height > 0 {
            photoSettings.maxPhotoDimensions = dimensions
        }

        let captureID = photoSettings.uniqueID
        let coordinator = SystemPhotoCaptureCoordinator(
            mode: mode,
            lens: lens,
            recordedAt: now,
            outputURL: outputURL,
            liveMovieURL: liveMovieURL
        ) { [weak self] result in
            guard let self = self else { return }
            self.activePhotoCaptures.removeValue(forKey: captureID)
            switch result {
            case .success(let pending):
                self.deliverPending(pending)
            case .failure:
                self.finishPendingSave()
                if case .running(let active) = self.state, active == runID {
                    self.onError?(.photoFailed)
                }
            }
            if case .stopping(let active) = self.state, active == runID, self.activePhotoCaptures.isEmpty {
                self.requestStopSessionResources(runID: runID)
            }
        }
        activePhotoCaptures[captureID] = coordinator
        pendingSaveCount += 1
        photoOutput.capturePhoto(with: photoSettings, delegate: coordinator)
        return true
    }

    // MARK: - Recording

    @discardableResult
    func startRecording() -> Bool {
        guard case .running = state,
              isReady,
              !isRecording,
              recordingStreams.isEmpty,
              !processors.isEmpty,
              let config = currentConfiguration else {
            return false
        }
        isRecording = true
        recordingStreams = Set(processors.map { $0.lens })
        pendingSaveCount += processors.count

        let now = Date()
        let includeAudio = audioProcessor != nil
        for processor in processors {
            fileSerial += 1
            let base = FileNames.cameraBaseName(mediaType: .video, lens: processor.lens, sequence: fileSerial, date: now)
            let outputURL = paths.cameraWorkDirectory.appendingPathComponent("\(base).mp4")
            processor.startRecording(outputURL: outputURL, codec: config.codec, includeAudio: includeAudio)
        }
        if includeAudio {
            audioProcessor?.setForwarding(true)
        }

        if config.hapticsEnabled {
            CameraFeedback.recordingStarted()
        }
        return true
    }

    func stopRecording() {
        guard case .running = state, isRecording else { return }
        stopRecordingInternal(triggerHaptic: true)
    }

    private func stopRecordingInternal(triggerHaptic: Bool) {
        guard isRecording else { return }
        isRecording = false
        audioProcessor?.setForwarding(false)
        if triggerHaptic, currentConfiguration?.hapticsEnabled == true {
            CameraFeedback.recordingStopped()
        }
        // Only streams still tracked in `recordingStreams` need endRecording; a stream whose
        // start already failed has resolved its pending save and was removed.
        let targets = processors.filter { recordingStreams.contains($0.lens) }
        for processor in targets {
            processor.endRecording()
        }
    }

    /// Single resolution point for each recording attempt (start failure or final file/failure).
    private func resolveRecordingStream(lens: CameraLens, outcome: RecordingOutcome, runID: Int) {
        guard isCurrentRun(runID) else { return }
        guard recordingStreams.remove(lens) != nil else { return }
        if recordingStreams.isEmpty {
            audioProcessor?.setForwarding(false)
        }

        switch outcome {
        case .failed(let error):
            finishPendingSave()
            handleRecordingStreamFailureIfNeeded(error)
        case .finished(let result):
            switch result {
            case .success(let fileURL):
                // `pendingSaveCount` already includes this recording attempt.
                deliverPending(PendingCameraMedia(mediaType: .video, fileURL: fileURL, lens: lens, recordedAt: Date()))
            case .failure(let error):
                finishPendingSave()
                handleRecordingStreamFailureIfNeeded(error)
            }
        }
    }

    private func handleRecordingStreamFailureIfNeeded(_ error: CameraError) {
        guard case .running = state, isRecording, recordingStreams.isEmpty else { return }
        isRecording = false
        audioProcessor?.setForwarding(false)
        if case .cancelled = error {
            return
        }
        onError?(error)
    }

    private func isCurrentRun(_ runID: Int) -> Bool {
        switch state {
        case .running(let active), .stopping(let active):
            return active == runID
        default:
            return false
        }
    }

    // MARK: - Delivery & pending saves

    private func deliverPending(_ pending: PendingCameraMedia) {
        guard let delivery = mediaDelivery else {
            finishPendingSave()
            return
        }
        delivery(pending) { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self = self else { return }
                switch outcome {
                case .saved, .sealedForRecovery:
                    try? FileManager.default.removeItem(at: pending.fileURL)
                    if let liveClipURL = pending.liveClipURL {
                        try? FileManager.default.removeItem(at: liveClipURL)
                    }
                case .savedWithoutLiveClip:
                    // Remove the already-imported raw photo so it is not imported twice; keep
                    // the raw companion clip for the next unlock's recovery pass.
                    try? FileManager.default.removeItem(at: pending.fileURL)
                case .failed:
                    // Both raw files stay in `.work/camera` for recovery after next unlock.
                    break
                }
                self.finishPendingSave()
            }
        }
    }

    private func finishPendingSave() {
        guard pendingSaveCount > 0 else { return }
        pendingSaveCount -= 1
        if pendingSaveCount == 0, case .stopping(let runID) = state {
            tryFinishStop(runID: runID)
        }
    }
}
