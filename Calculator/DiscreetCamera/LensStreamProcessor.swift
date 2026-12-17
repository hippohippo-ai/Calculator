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
        if let recorder = recorder {
            let presentationTime = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            recorder.appendVideo(pixelBuffer: pixelBuffer, presentationTime: presentationTime)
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

    /// Snapshot of the latest video frame, encoded as HEIC/JPEG off this queue.
    /// `completion` is called on the main queue.
    func capturePhoto(
        to outputURL: URL,
        format: PhotoFormat,
        quality: Double,
        completion: @escaping (Result<PendingCameraMedia, CameraError>) -> Void
    ) {
        queue.async { [weak self] in
            guard let self = self, let buffer = self.latestPixelBuffer else {
                DispatchQueue.main.async { completion(.failure(.notReady)) }
                return
            }
            let lens = self.lens
            let recordedAt = Date()
            PhotoEncoder.writePhoto(from: buffer, format: format, quality: quality, to: outputURL) { result in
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
}
