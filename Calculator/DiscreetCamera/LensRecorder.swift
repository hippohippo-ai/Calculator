import Foundation
import AVFoundation

/// One `AVAssetWriter` per lens stream. Produces an independent MP4 (HEVC or H.264),
/// optionally with an AAC audio track. All mutable writer state is confined to
/// `writerQueue`; callbacks to the owner are delivered on the main queue.
final class LensRecorder {
    private let outputURL: URL
    private let writerQueue: DispatchQueue
    private let assetWriter: AVAssetWriter
    private let videoInput: AVAssetWriterInput
    private let pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor
    private let audioInput: AVAssetWriterInput?
    private let onFailure: (CameraError) -> Void

    private var sessionStarted = false
    private var protectionApplied = false
    private var finishRequested = false
    private var finished = false
    private var finishResult: Result<URL, CameraError>?
    private var waitingFinishCompletions: [(Result<URL, CameraError>) -> Void] = []
    private var failureReported = false

    private init(
        outputURL: URL,
        writerQueue: DispatchQueue,
        assetWriter: AVAssetWriter,
        videoInput: AVAssetWriterInput,
        pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor,
        audioInput: AVAssetWriterInput?,
        protectionApplied: Bool,
        onFailure: @escaping (CameraError) -> Void
    ) {
        self.outputURL = outputURL
        self.writerQueue = writerQueue
        self.assetWriter = assetWriter
        self.videoInput = videoInput
        self.pixelBufferAdaptor = pixelBufferAdaptor
        self.audioInput = audioInput
        self.protectionApplied = protectionApplied
        self.onFailure = onFailure
    }

    /// Creates the writer, video/audio inputs and pixel buffer adaptor. The adaptor is
    /// matched to the first frame's dimensions and pixel format so every later frame from
    /// the same connection can be appended directly.
    ///
    /// `AVAssetWriter` fails if a file already exists at the output URL, so the file must
    /// not be pre-created here; the writer creates it and `.complete` protection is applied
    /// immediately after `startWriting()`.
    static func make(
        outputURL: URL,
        firstPixelBuffer: CVPixelBuffer,
        codec: VideoCodec,
        includeAudio: Bool,
        onFailure: @escaping (CameraError) -> Void
    ) throws -> LensRecorder {
        let fm = FileManager.default
        try SecureFileStore.createDirectory(at: outputURL.deletingLastPathComponent())
        if fm.fileExists(atPath: outputURL.path) {
            try fm.removeItem(at: outputURL)
        }

        let width = CVPixelBufferGetWidth(firstPixelBuffer)
        let height = CVPixelBufferGetHeight(firstPixelBuffer)
        guard width > 0, height > 0, width % 2 == 0, height % 2 == 0 else {
            try? fm.removeItem(at: outputURL)
            throw CameraError.recordingFailed("视频帧尺寸无效，无法编码。")
        }

        let writer: AVAssetWriter
        do {
            // Write a standard progressive MP4. Fragmented MP4s (movieFragmentInterval)
            // can be rejected or left unplayable by local AVPlayer, especially for short
            // clips that end before the first fragment boundary. Background/lock drains
            // always stop and finish the writer, so a normal MP4 is the safe default.
            writer = try AVAssetWriter(outputURL: outputURL, fileType: .mp4)
        } catch {
            try? fm.removeItem(at: outputURL)
            throw CameraError.writeFailed(error.localizedDescription)
        }
        // In case the writer created the file eagerly, protect it before writing starts.
        try? SecureFileStore.setCompleteProtection(at: outputURL)

        let compression: [String: Any] = {
            var settings: [String: Any] = [
                AVVideoAverageBitRateKey: Self.bitrate(width: width, height: height, codec: codec),
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 30
            ]
            if codec == .h264 {
                settings[AVVideoProfileLevelKey] = AVVideoProfileLevelH264HighAutoLevel
            }
            return settings
        }()
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: codec.avCodec,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(videoInput) else {
            try? fm.removeItem(at: outputURL)
            throw CameraError.recordingFailed("无法添加视频编码轨道。")
        }
        writer.add(videoInput)

        let pixelFormat = CVPixelBufferGetPixelFormatType(firstPixelBuffer)
        let sourceAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: pixelFormat),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: sourceAttributes
        )

        var audioInput: AVAssetWriterInput?
        if includeAudio {
            let audioSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44100,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 64_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            let message = writer.error?.localizedDescription ?? "无法开始写入录像。"
            try? fm.removeItem(at: outputURL)
            throw CameraError.writeFailed(message)
        }
        var protectionApplied = false
        if fm.fileExists(atPath: outputURL.path) {
            do {
                try SecureFileStore.setCompleteProtection(at: outputURL)
                protectionApplied = true
            } catch {
                writer.cancelWriting()
                try? fm.removeItem(at: outputURL)
                throw CameraError.writeFailed(error.localizedDescription)
            }
        }

        return LensRecorder(
            outputURL: outputURL,
            writerQueue: DispatchQueue(label: "com.discreetvault.camera.recorder.\(UUID().uuidString)", qos: .userInitiated),
            assetWriter: writer,
            videoInput: videoInput,
            pixelBufferAdaptor: adaptor,
            audioInput: audioInput,
            protectionApplied: protectionApplied,
            onFailure: onFailure
        )
    }

    // MARK: - Appending

    func appendVideo(pixelBuffer: CVPixelBuffer, presentationTime: CMTime) {
        writerQueue.async { [weak self] in
            guard let self = self, !self.finished, !self.finishRequested else { return }
            switch self.assetWriter.status {
            case .failed:
                self.reportFailureIfNeeded(Self.cameraError(from: self.assetWriter.error, fallback: "录像写入失败。"))
                return
            case .writing:
                break
            default:
                return
            }
            if !self.sessionStarted {
                self.assetWriter.startSession(atSourceTime: presentationTime)
                self.sessionStarted = true
                self.enforceFileProtectionIfPossible()
            }
            guard self.videoInput.isReadyForMoreMediaData else { return }
            if !self.pixelBufferAdaptor.append(pixelBuffer, withPresentationTime: presentationTime) {
                self.reportFailureIfNeeded(Self.cameraError(from: self.assetWriter.error, fallback: "无法写入视频帧。"))
                return
            }
            // Covers writers that create the output file only when the first frame arrives.
            self.enforceFileProtectionIfPossible()
        }
    }

    /// Applies `.complete` protection once the writer has created the output file.
    /// Must be called on `writerQueue`.
    private func enforceFileProtectionIfPossible() {
        guard !protectionApplied, FileManager.default.fileExists(atPath: outputURL.path) else { return }
        do {
            try SecureFileStore.setCompleteProtection(at: outputURL)
            protectionApplied = true
        } catch {
            reportFailureIfNeeded(.writeFailed(error.localizedDescription))
        }
    }

    func appendAudio(sampleBuffer: CMSampleBuffer) {
        writerQueue.async { [weak self] in
            guard let self = self, !self.finished, !self.finishRequested,
                  let audioInput = self.audioInput, self.sessionStarted,
                  self.assetWriter.status == .writing else { return }
            guard audioInput.isReadyForMoreMediaData else { return }
            if !audioInput.append(sampleBuffer), self.assetWriter.status == .failed {
                self.reportFailureIfNeeded(Self.cameraError(from: self.assetWriter.error, fallback: "无法写入音频。"))
            }
        }
    }

    // MARK: - Finishing

    func finish(completion: @escaping (Result<URL, CameraError>) -> Void) {
        writerQueue.async { [weak self] in
            guard let self = self else {
                DispatchQueue.main.async { completion(.failure(.cancelled)) }
                return
            }
            if self.finished {
                let result = self.finishResult ?? .failure(.cancelled)
                DispatchQueue.main.async { completion(result) }
                return
            }
            if self.finishRequested {
                self.waitingFinishCompletions.append(completion)
                return
            }
            self.finishRequested = true

            let status = self.assetWriter.status
            if status == .failed || status == .cancelled || !self.sessionStarted {
                let error: CameraError
                if status == .failed {
                    error = Self.cameraError(from: self.assetWriter.error, fallback: "录像写入失败。")
                } else {
                    error = .cancelled
                }
                self.assetWriter.cancelWriting()
                try? FileManager.default.removeItem(at: self.outputURL)
                self.completeFinish(.failure(error), primary: completion)
                return
            }

            self.videoInput.markAsFinished()
            self.audioInput?.markAsFinished()

            // Strong capture keeps this recorder alive until AVAssetWriter reports completion,
            // even after the stream processor drops its reference.
            self.assetWriter.finishWriting { [self] in
                let result: Result<URL, CameraError>
                if self.assetWriter.status == .completed,
                   FileManager.default.fileExists(atPath: self.outputURL.path) {
                    let attributes = try? FileManager.default.attributesOfItem(atPath: self.outputURL.path)
                    let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
                    if size > 0 {
                        do {
                            try SecureFileStore.setCompleteProtection(at: self.outputURL)
                            result = .success(self.outputURL)
                        } catch {
                            result = .failure(.writeFailed(error.localizedDescription))
                        }
                    } else {
                        result = .failure(.recordingFailed("录像文件为空。"))
                    }
                } else {
                    result = .failure(Self.cameraError(from: self.assetWriter.error, fallback: "录像写入未完成。"))
                }
                if case .failure = result {
                    try? FileManager.default.removeItem(at: self.outputURL)
                }
                self.writerQueue.async {
                    self.completeFinish(result, primary: completion)
                }
            }
        }
    }

    // MARK: - Private

    private func completeFinish(_ result: Result<URL, CameraError>, primary: @escaping (Result<URL, CameraError>) -> Void) {
        finished = true
        finishResult = result
        let waiting = waitingFinishCompletions
        waitingFinishCompletions.removeAll()
        DispatchQueue.main.async {
            primary(result)
            for completion in waiting {
                completion(result)
            }
        }
    }

    private func reportFailureIfNeeded(_ error: CameraError) {
        guard !failureReported else { return }
        failureReported = true
        let callback = onFailure
        DispatchQueue.main.async {
            callback(error)
        }
    }

    private static func cameraError(from error: Error?, fallback: String) -> CameraError {
        if let error = error, !error.localizedDescription.isEmpty {
            return .recordingFailed(error.localizedDescription)
        }
        return .recordingFailed(fallback)
    }

    static func bitrate(width: Int, height: Int, codec: VideoCodec) -> Int {
        let pixels = Double(width) * Double(height)
        let bitsPerPixel: Double = codec == .hevc ? 0.11 : 0.15
        let raw = pixels * 30.0 * bitsPerPixel
        return Int(min(max(raw, 1_500_000), 80_000_000))
    }
}
