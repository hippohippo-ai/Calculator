import Foundation
import AVFoundation

struct BuiltLensStream {
    let lens: CameraLens
    let device: AVCaptureDevice
    let format: AVCaptureDevice.Format
    let videoInput: AVCaptureDeviceInput
    let videoOutput: AVCaptureVideoDataOutput
    let connection: AVCaptureConnection
}

struct BuiltAudioStream {
    let audioInput: AVCaptureDeviceInput
    let audioOutput: AVCaptureAudioDataOutput
    let connection: AVCaptureConnection
}

struct BuiltCameraSession {
    let session: AVCaptureSession
    let isMultiCam: Bool
    let streams: [BuiltLensStream]
    let audio: BuiltAudioStream?
    let effectiveResolution: VideoResolution
    let hardwareCost: Float?
    let systemPressureCost: Float?
    /// Present only when the single-lens strict-silent system photo pipeline is active.
    let photoOutput: AVCapturePhotoOutput?
    /// Actual photo pipeline for this session (real system format or silent fallback).
    let photoMode: CameraPhotoCaptureMode
}

/// Builds a fully connected capture session on a background queue.
///
/// - One lens with Live or Pro RAW enabled: first tries a `.photo` session with
///   `AVCapturePhotoOutput` for a real system Live Photo or Apple ProRAW, but only when the
///   output confirms shutter sound suppression is supported. If any capability or format
///   check fails, the silent frame-grab pipeline below is built instead.
/// - One lens otherwise: standard `AVCaptureSession`, automatic connections.
/// - Two lenses: `AVCaptureMultiCamSession` with manual input/output/connection wiring.
///   Dual-camera sessions always use the silent frame-grab pipeline.
/// - Every legacy candidate plan is committed and its `hardwareCost` / `systemPressureCost`
///   checked before it is accepted; failing plans fall through to the next rung.
enum CameraSessionBuilder {
    static func build(
        deviceEntries: [(lens: CameraLens, device: AVCaptureDevice)],
        configuration: CameraConfiguration,
        includeAudio: Bool
    ) throws -> BuiltCameraSession {
        guard !deviceEntries.isEmpty else {
            throw CameraError.noCameraAvailable
        }
        guard deviceEntries.count <= 2 else {
            throw CameraError.configurationFailed("最多只能同时使用两个镜头。")
        }
        let isMultiCam = deviceEntries.count > 1
        if isMultiCam && !AVCaptureMultiCamSession.isMultiCamSupported {
            throw CameraError.multiCamUnsupported
        }

        // Real Live Photo / Apple ProRAW use AVCapturePhotoOutput. Only single-lens
        // sessions attempt it, and only when the system guarantees shutter sound
        // suppression. Any other case falls through to the silent legacy pipeline.
        if !isMultiCam, let systemMode = requestedSystemPhotoMode(for: configuration) {
            if let built = buildSystemPhotoCandidate(
                entry: deviceEntries[0],
                configuration: configuration,
                includeAudio: includeAudio,
                mode: systemMode
            ) {
                return built
            }
        }

        let legacyMode = legacyPhotoMode(for: configuration)
        let plans = CameraFormatPlanner.plans(for: deviceEntries, configuration: configuration)
        guard !plans.isEmpty else {
            if isMultiCam {
                throw CameraError.multiCamUnsupported
            }
            throw CameraError.configurationFailed("没有找到适合所选分辨率的 30fps 视频格式。")
        }

        var lastError: CameraError = .configurationFailed("无法配置相机会话。")
        for plan in plans {
            do {
                return try buildCandidate(
                    plan: plan,
                    isMultiCam: isMultiCam,
                    includeAudio: includeAudio,
                    photoMode: legacyMode
                )
            } catch let error as CameraError {
                lastError = error
            } catch {
                lastError = .configurationFailed(error.localizedDescription)
            }
        }
        throw lastError
    }

    private static func requestedSystemPhotoMode(for configuration: CameraConfiguration) -> CameraPhotoCaptureMode? {
        if configuration.proRAWEnabled { return .appleProRAW }
        if configuration.livePhotoEnabled { return .systemLivePhoto }
        return nil
    }

    private static func legacyPhotoMode(for configuration: CameraConfiguration) -> CameraPhotoCaptureMode {
        if configuration.livePhotoEnabled && !configuration.proRAWEnabled { return .legacyLiveClip }
        if configuration.proRAWEnabled { return .legacyLosslessTIFF }
        return .standard
    }

    // MARK: - System photo pipeline (single lens, strict silent shutter only)

    /// Builds a `.photo` preset session for a real system Live Photo or Apple ProRAW.
    /// Returns nil unless strict shutter sound suppression and the requested format are
    /// supported, so the caller can silently rebuild the legacy silent pipeline.
    private static func buildSystemPhotoCandidate(
        entry: (lens: CameraLens, device: AVCaptureDevice),
        configuration: CameraConfiguration,
        includeAudio: Bool,
        mode: CameraPhotoCaptureMode
    ) -> BuiltCameraSession? {
        let session = AVCaptureSession()
        session.beginConfiguration()
        var committed = false
        defer {
            if !committed {
                session.commitConfiguration()
            }
        }

        guard session.canSetSessionPreset(.photo) else { return nil }
        // Real system Live Photos must stay microphone-free and silent. If the user enabled
        // audio recording, fall back to the legacy silent Live clip so video can keep audio.
        if mode == .systemLivePhoto && includeAudio { return nil }
        session.sessionPreset = .photo
        disableTorch(on: entry.device)

        guard let input = try? AVCaptureDeviceInput(device: entry.device),
              session.canAddInput(input) else {
            return nil
        }
        session.addInput(input)

        let videoOutput = AVCaptureVideoDataOutput()
        videoOutput.alwaysDiscardsLateVideoFrames = true
        // `.photo` sessions deliver camera-managed preview-sized buffers so the existing
        // LensRecorder can keep recording safely while real Live/ProRAW is active. Video
        // resolution/aspect therefore differs from the selected video preset (documented
        // in Settings) instead of feeding full-sensor photo frames to AVAssetWriter.
        videoOutput.automaticallyConfiguresOutputBufferDimensions = false
        videoOutput.deliversPreviewSizedOutputBuffers = true
        guard session.canAddOutput(videoOutput) else { return nil }
        session.addOutput(videoOutput)
        configureVideoOutputSettings(for: [videoOutput])

        let photoOutput = AVCapturePhotoOutput()
        guard session.canAddOutput(photoOutput) else { return nil }
        session.addOutput(photoOutput)

        // Strict silence gate: never keep a photo output that cannot guarantee the system
        // shutter sound is suppressed in this environment (for example restricted regions).
        guard photoOutput.isShutterSoundSuppressionSupported else { return nil }

        switch mode {
        case .systemLivePhoto:
            guard photoOutput.isLivePhotoCaptureSupported else { return nil }
            photoOutput.isLivePhotoCaptureEnabled = true
        case .appleProRAW:
            guard photoOutput.isAppleProRAWSupported else { return nil }
            photoOutput.isAppleProRAWEnabled = true
        default:
            return nil
        }

        guard let videoConnection = videoOutput.connection(with: .video) else { return nil }
        applyOrientationAndMirroring(to: videoConnection, lens: entry.lens)
        if let photoConnection = photoOutput.connection(with: .video) {
            applyOrientationAndMirroring(to: photoConnection, lens: entry.lens)
        }

        let audioStream: BuiltAudioStream? = includeAudio ? addAudioStream(to: session, isMultiCam: false) : nil
        session.commitConfiguration()
        committed = true

        // Validate the requested photo codec / RAW format after the `.photo` preset has
        // selected the active format and the photo output configuration is committed.
        switch mode {
        case .systemLivePhoto:
            let codec: AVVideoCodecType = configuration.photoFormat == .heic ? .hevc : .jpeg
            guard photoOutput.availablePhotoCodecTypes.contains(codec) else { return nil }
        case .appleProRAW:
            guard photoOutput.availableRawPhotoPixelFormatTypes.contains(where: {
                AVCapturePhotoOutput.isAppleProRAWPixelFormat($0)
            }) else { return nil }
        default:
            return nil
        }

        // The `.photo` preset selects the active photo format at commit time. Request its
        // largest still dimensions and quality prioritization before the session starts.
        session.beginConfiguration()
        photoOutput.maxPhotoQualityPrioritization = .quality
        let supportedDimensions = entry.device.activeFormat.supportedMaxPhotoDimensions
        if let largest = supportedDimensions.max(by: {
            Int($0.width) * Int($0.height) < Int($1.width) * Int($1.height)
        }) {
            photoOutput.maxPhotoDimensions = largest
        }
        session.commitConfiguration()

        guard photoOutput.isShutterSoundSuppressionSupported else { return nil }
        guard let finalVideoConnection = videoOutput.connection(with: .video) else { return nil }
        let stream = BuiltLensStream(
            lens: entry.lens,
            device: entry.device,
            format: entry.device.activeFormat,
            videoInput: input,
            videoOutput: videoOutput,
            connection: finalVideoConnection
        )
        return BuiltCameraSession(
            session: session,
            isMultiCam: false,
            streams: [stream],
            audio: audioStream,
            effectiveResolution: configuration.resolution,
            hardwareCost: nil,
            systemPressureCost: nil,
            photoOutput: photoOutput,
            photoMode: mode
        )
    }

    private static func disableTorch(on device: AVCaptureDevice) {
        guard device.hasTorch, device.isTorchAvailable, device.isTorchModeSupported(.off) else { return }
        do {
            try device.lockForConfiguration()
            defer { device.unlockForConfiguration() }
            if device.isTorchModeSupported(.off) {
                device.torchMode = .off
            }
        } catch {
            // If the torch cannot be configured here, the legacy fallback still retries.
        }
    }

    // MARK: - Legacy silent candidate construction

    private static func buildCandidate(
        plan: CameraFormatPlanner.Plan,
        isMultiCam: Bool,
        includeAudio: Bool,
        photoMode: CameraPhotoCaptureMode
    ) throws -> BuiltCameraSession {
        let session: AVCaptureSession = isMultiCam ? AVCaptureMultiCamSession() : AVCaptureSession()
        session.beginConfiguration()
        session.sessionPreset = .inputPriority
        var committed = false

        do {
            var streams: [BuiltLensStream] = []
            for entry in plan.lenses {
                try configure(device: entry.device, format: entry.format)
                let input = try AVCaptureDeviceInput(device: entry.device)
                input.videoMinFrameDurationOverride = CameraFormatPlanner.frameDuration

                let output = AVCaptureVideoDataOutput()
                output.alwaysDiscardsLateVideoFrames = true

                guard session.canAddInput(input) else {
                    throw CameraError.configurationFailed("无法添加相机输入（\(entry.lens.displayName)）。")
                }
                if isMultiCam {
                    session.addInputWithNoConnections(input)
                } else {
                    session.addInput(input)
                }

                guard session.canAddOutput(output) else {
                    throw CameraError.configurationFailed("无法添加相机视频输出。")
                }

                if isMultiCam {
                    session.addOutputWithNoConnections(output)
                    guard let port = input.ports.first(where: { $0.mediaType == .video }) else {
                        throw CameraError.configurationFailed("无法找到相机视频端口。")
                    }
                    let connection = AVCaptureConnection(inputPorts: [port], output: output)
                    guard session.canAddConnection(connection) else {
                        throw CameraError.configurationFailed("无法建立双摄视频连接。")
                    }
                    session.addConnection(connection)
                    applyOrientationAndMirroring(to: connection, lens: entry.lens)
                    streams.append(BuiltLensStream(
                        lens: entry.lens,
                        device: entry.device,
                        format: entry.format,
                        videoInput: input,
                        videoOutput: output,
                        connection: connection
                    ))
                } else {
                    session.addOutput(output)
                    guard let connection = output.connection(with: .video) else {
                        throw CameraError.configurationFailed("无法建立相机视频连接。")
                    }
                    applyOrientationAndMirroring(to: connection, lens: entry.lens)
                    streams.append(BuiltLensStream(
                        lens: entry.lens,
                        device: entry.device,
                        format: entry.format,
                        videoInput: input,
                        videoOutput: output,
                        connection: connection
                    ))
                }
            }

            let audioStream: BuiltAudioStream? = includeAudio ? addAudioStream(to: session, isMultiCam: isMultiCam) : nil
            configureVideoOutputSettings(for: streams)

            session.commitConfiguration()
            committed = true

            if let multi = session as? AVCaptureMultiCamSession {
                let hardwareCost = multi.hardwareCost
                let pressureCost = multi.systemPressureCost
                // Require both budgets to stay within 1.0. Plans that exceed either budget
                // are discarded and the format planner's next rung is tried.
                if hardwareCost > 1.0 || pressureCost > 1.0 {
                    throw CameraError.hardwareCostExceeded
                }
                return BuiltCameraSession(
                    session: session,
                    isMultiCam: true,
                    streams: streams,
                    audio: audioStream,
                    effectiveResolution: plan.effectiveResolution,
                    hardwareCost: hardwareCost,
                    systemPressureCost: pressureCost,
                    photoOutput: nil,
                    photoMode: photoMode
                )
            }

            return BuiltCameraSession(
                session: session,
                isMultiCam: false,
                streams: streams,
                audio: audioStream,
                effectiveResolution: plan.effectiveResolution,
                hardwareCost: nil,
                systemPressureCost: nil,
                photoOutput: nil,
                photoMode: photoMode
            )
        } catch {
            if !committed {
                session.commitConfiguration()
            }
            throw error
        }
    }

    private static func configure(device: AVCaptureDevice, format: AVCaptureDevice.Format) throws {
        do {
            try device.lockForConfiguration()
        } catch {
            throw CameraError.configurationFailed("无法锁定相机配置（\(device.localizedName)）。")
        }
        defer { device.unlockForConfiguration() }
        device.activeFormat = format
        let duration = CameraFormatPlanner.frameDuration
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        // Force the torch (and therefore any flash illumination) off, even if the user
        // had turned it on from Control Center before entering the black screen.
        if device.hasTorch, device.isTorchAvailable, device.isTorchModeSupported(.off) {
            device.torchMode = .off
        }
    }

    private static func applyOrientationAndMirroring(to connection: AVCaptureConnection, lens: CameraLens) {
        // Rotating the video connection physically rotates the pixel buffers into portrait
        // orientation (QA1744) so recordings and frame-grabbed photos stay upright.
        if connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90
        }
        if lens.isFront, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    private static func configureVideoOutputSettings(for streams: [BuiltLensStream]) {
        configureVideoOutputSettings(for: streams.map { $0.videoOutput })
    }

    private static func configureVideoOutputSettings(for outputs: [AVCaptureVideoDataOutput]) {
        for output in outputs {
            let available = output.availableVideoPixelFormatTypes
            if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                ]
            } else if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
                output.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
                ]
            }
            // If neither is listed (or the list is not populated yet), leave the output's
            // default uncompressed format; the photo/recording pipeline accepts it.
        }
    }

    private static func addAudioStream(to session: AVCaptureSession, isMultiCam: Bool) -> BuiltAudioStream? {
        guard let device = AVCaptureDevice.default(for: .audio) else { return nil }
        guard let input = try? AVCaptureDeviceInput(device: device) else { return nil }
        let output = AVCaptureAudioDataOutput()
        guard session.canAddInput(input), session.canAddOutput(output) else { return nil }

        if isMultiCam {
            session.addInputWithNoConnections(input)
            session.addOutputWithNoConnections(output)
            guard let port = input.ports.first(where: { $0.mediaType == .audio }) else {
                session.removeOutput(output)
                session.removeInput(input)
                return nil
            }
            let connection = AVCaptureConnection(inputPorts: [port], output: output)
            guard session.canAddConnection(connection) else {
                session.removeOutput(output)
                session.removeInput(input)
                return nil
            }
            session.addConnection(connection)
            return BuiltAudioStream(audioInput: input, audioOutput: output, connection: connection)
        }

        session.addInput(input)
        session.addOutput(output)
        guard let connection = output.connection(with: .audio) else {
            session.removeOutput(output)
            session.removeInput(input)
            return nil
        }
        return BuiltAudioStream(audioInput: input, audioOutput: output, connection: connection)
    }
}
