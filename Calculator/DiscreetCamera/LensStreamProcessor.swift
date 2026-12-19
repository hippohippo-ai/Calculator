import Foundation
import AVFoundation

/// Receives frames for exactly one lens from an `AVCaptureVideoDataOutput` and owns that
/// lens's latest pixel buffer and `LensRecorder`. Delegate callbacks and recorder control
/// are serialized on `queue`, so capture/record start/stop cannot race with new frames.
final class LensStreamProcessor: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let lens: CameraLens
    let queue: DispatchQueue

    /// All callbacks are delivered on the main queue.
    var onFirstFrame: (() -> Void)?
    var onStreamFailure: ((CameraError) -> Void)?
    var onRecordingStartFailed: ((CameraError) -> Void)?
    var onRecordingFinished: ((Result<URL, CameraError>) -> Void)?

    private var latestPixelBuffer: CVPixelBuffer?
    private var recorder: LensRecorder?
    private var hasReportedFirstFrame = false

    /// Short silent recorder for a Live-mode photo companion clip. Confined to `queue`.
    private var liveRecorder: LensRecorder?
    private var activeLiveCapture: LiveCaptureState?
    private static let liveClipDuration: TimeInterval = 2.0

    /// Coordinates a still photo and its Live companion clip so both are delivered as one
    /// pending item. All mutable fields are confined to `queue`.
    private final class LiveCaptureState {
        let lens: CameraLens
        let recordedAt: Date
        let completion: (Result<PendingCameraMedia, CameraError>) -> Void
        var photoResult: Result<URL, CameraError>?
        var clipFinished = false
        var clipResultURL: URL?
        var finalized = false

        init(
            lens: CameraLens,
            recordedAt: Date,
            completion: @escaping (Result<PendingCameraMedia, CameraError>) -> Void
        ) {
            self.lens = lens
            self.recordedAt = recordedAt
            self.completion = completion
        }
    }

    init(lens: CameraLens) {
        self.lens = lens
        self.queue = DispatchQueue(label: "com.discreetvault.camera.stream.\(lens.rawValue)", qos: .userInitiated)
        super.init()
    }

    // MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        latestPixelBuffer = pixelBuffer
        if !hasReportedFirstFrame {
            hasReportedFirstFrame = true
            DispatchQueue.main.async { [weak self] in
                self?.onFirstFrame?()
            }
        }
        if recorder != nil || liveRecorder != nil {
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            recorder?.appendVideo(pixelBuffer: pixelBuffer, presentationTime: presentationTime)
            liveRecorder?.appendVideo(pixelBuffer: pixelBuffer, presentationTime: presentationTime)
        }
    }

    // MARK: - Recording

    /// Creates the recorder from the most recent frame. Success is silent; failure is
    /// reported through `onRecordingStartFailed`. Stops/end results go through
    /// `onRecordingFinished` exactly once per `endRecording` call.
    func startRecording(outputURL: URL, codec: VideoCodec, includeAudio: Bool) {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard self.recorder == nil else {
                DispatchQueue.main.async { self.onRecordingStartFailed?(.recordingFailed("录像已在运行。")) }
                return
            }
            // A Live companion clip from a just-taken photo must not keep encoding alongside
            // the main recording (four concurrent writers with two lenses). Finish it now so
            // the still photo is delivered with its short clip instead of failing.
            if self.liveRecorder != nil {
                self.finishLiveRecorderIfCurrent()
            }
            guard let buffer = self.latestPixelBuffer else {
                DispatchQueue.main.async { self.onRecordingStartFailed?(.notReady) }
                return
            }
            do {
                let recorder = try LensRecorder.make(
                    outputURL: outputURL,
                    firstPixelBuffer: buffer,
                    codec: codec,
                    includeAudio: includeAudio
                ) { [weak self] error in
                    // LensRecorder delivers onFailure on the main queue.
                    self?.onStreamFailure?(error)
                }
                self.recorder = recorder
            } catch {
                let cameraError: CameraError
                if let typed = error as? CameraError {
                    cameraError = typed
                } else {
                    cameraError = .recordingFailed(error.localizedDescription)
                }
                DispatchQueue.main.async { self.onRecordingStartFailed?(cameraError) }
            }
        }
    }

    /// Thread-safe (audio queue may call this); forwards to the recorder on this stream's
    /// serial queue so audio and video appends stay ordered with start/finish.
    func appendAudio(sampleBuffer: CMSampleBuffer) {
        queue.async { [weak self] in
            self?.recorder?.appendAudio(sampleBuffer: sampleBuffer)
        }
    }

    func endRecording() {
        queue.async { [weak self] in
            guard let self = self else { return }
            guard let recorder = self.recorder else {
                DispatchQueue.main.async { self.onRecordingFinished?(.failure(.cancelled)) }
                return
            }
            self.recorder = nil
            recorder.finish { [weak self] result in
                self?.onRecordingFinished?(result)
            }
        }
    }

    // MARK: - Photo

    /// Snapshot of the latest video frame, encoded off this queue. When `liveClipURL` is
    /// given and no other recording is running, a short silent companion clip is recorded
    /// from the same frames and delivered together with the still. `completion` is called
    /// on the main queue exactly once.
    func capturePhoto(
        to outputURL: URL,
        format: PhotoFormat,
        quality: Double,
        lossless: Bool = false,
        liveClipURL: URL? = nil,
        codec: VideoCodec = .hevc,
        completion: @escaping (Result<PendingCameraMedia, CameraError>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self = self, let buffer = self.latestPixelBuffer else {
                DispatchQueue.main.async { completion(.failure(.notReady)) }
                return
            }
            let lens = self.lens
            let recordedAt = Date()

            if let liveClipURL = liveClipURL,
               self.recorder == nil,
               self.liveRecorder == nil,
               self.activeLiveCapture == nil {
                self.beginLivePhotoCapture(
                    outputURL: outputURL,
                    clipURL: liveClipURL,
                    format: format,
                    quality: quality,
                    lossless: lossless,
                    codec: codec,
                    buffer: buffer,
                    lens: lens,
                    recordedAt: recordedAt,
                    completion: completion
                )
                return
            }

            PhotoEncoder.writePhoto(
                from: buffer,
                format: format,
                quality: quality,
                lossless: lossless,
                to: outputURL
            ) { result in
                // PhotoEncoder delivers on the main queue.
                switch result {
                case .success(let fileURL):
                    completion(.success(PendingCameraMedia(mediaType: .photo, fileURL: fileURL, lens: lens, recordedAt: recordedAt)))
                case .failure(let error):
                    completion(.failure(error))
                }
            }
        }
    }

    /// Ends any in-flight Live companion recording early so teardown can drain the pending
    /// photo without waiting for the full clip duration.
    func finishLiveCaptureForTeardown() {
        queue.async { [weak self] in
            self?.finishLiveRecorderIfCurrent()
        }
    }

    // MARK: - Live photo clip (all helpers run on `queue`)

    private func beginLivePhotoCapture(
        outputURL: URL,
        clipURL: URL,
        format: PhotoFormat,
        quality: Double,
        lossless: Bool,
        codec: VideoCodec,
        buffer: CVPixelBuffer,
        lens: CameraLens,
        recordedAt: Date,
        completion: @escaping (Result<PendingCameraMedia, CameraError>) -> Void
    ) {
        let state = LiveCaptureState(lens: lens, recordedAt: recordedAt, completion: completion)

        var clipRecorder: LensRecorder?
        do {
            clipRecorder = try LensRecorder.make(
                outputURL: clipURL,
                firstPixelBuffer: buffer,
                codec: codec,
                includeAudio: false
            ) { _ in
                // A companion clip failure must never stop the camera; `finish` reports it
                // as a missing clip and the still photo is delivered on its own.
            }
        } catch {
            clipRecorder = nil
        }

        activeLiveCapture = state
        if let clipRecorder = clipRecorder {
            liveRecorder = clipRecorder
            queue.asyncAfter(deadline: .now() + Self.liveClipDuration) { [weak self] in
                self?.finishLiveRecorderIfCurrent()
            }
        } else {
            state.clipFinished = true
        }

        PhotoEncoder.writePhoto(
            from: buffer,
            format: format,
            quality: quality,
            lossless: lossless,
            to: outputURL
        ) { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                state.photoResult = result
                self.finalizeLiveCaptureIfReady(state)
            }
        }
    }

    private func finishLiveRecorderIfCurrent() {
        guard let recorder = liveRecorder else { return }
        liveRecorder = nil
        recorder.finish { [weak self] result in
            guard let self = self else { return }
            self.queue.async {
                guard let state = self.activeLiveCapture else { return }
                state.clipFinished = true
                if case .success(let url) = result {
                    state.clipResultURL = url
                }
                self.finalizeLiveCaptureIfReady(state)
            }
        }
    }

    private func finalizeLiveCaptureIfReady(_ state: LiveCaptureState) {
        guard !state.finalized, state.clipFinished, let photoResult = state.photoResult else { return }
        state.finalized = true
        if activeLiveCapture === state {
            activeLiveCapture = nil
        }
        switch photoResult {
        case .success(let photoURL):
            let pending = PendingCameraMedia(
                mediaType: .photo,
                fileURL: photoURL,
                lens: state.lens,
                recordedAt: state.recordedAt,
                liveClipURL: state.clipResultURL
            )
            DispatchQueue.main.async { state.completion(.success(pending)) }
        case .failure(let error):
            if let clipURL = state.clipResultURL {
                try? FileManager.default.removeItem(at: clipURL)
            }
            DispatchQueue.main.async { state.completion(.failure(error)) }
        }
    }
}
