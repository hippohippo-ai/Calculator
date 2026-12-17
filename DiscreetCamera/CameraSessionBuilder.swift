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
}

/// Builds a fully connected capture session on a background queue.
///
/// - One lens: standard `AVCaptureSession`, automatic connections.
/// - Two lenses: `AVCaptureMultiCamSession` with manual input/output/connection wiring.
/// - Every candidate plan is committed and its `hardwareCost` / `systemPressureCost`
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
                return try buildCandidate(plan: plan, isMultiCam: isMultiCam, includeAudio: includeAudio)
            } catch let error as CameraError {
                lastError = error
            } catch {
                lastError = .configurationFailed(error.localizedDescription)
            }
        }
        throw lastError
    }

    // MARK: - Candidate construction

    private static func buildCandidate(
        plan: CameraFormatPlanner.Plan,
        isMultiCam: Bool,
        includeAudio: Bool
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
                configureVideoOutputSettings(for: streams)
                return BuiltCameraSession(
                    session: session,
                    isMultiCam: true,
                    streams: streams,
                    audio: audioStream,
                    effectiveResolution: plan.effectiveResolution,
                    hardwareCost: hardwareCost,
                    systemPressureCost: pressureCost
                )
            }

            configureVideoOutputSettings(for: streams)
            return BuiltCameraSession(
                session: session,
                isMultiCam: false,
                streams: streams,
                audio: audioStream,
                effectiveResolution: plan.effectiveResolution,
                hardwareCost: nil,
                systemPressureCost: nil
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
        // Setting videoOrientation on an AVCaptureVideoDataOutput connection physically
        // rotates the pixel buffers into portrait orientation (QA1744).
        if connection.isVideoOrientationSupported {
            connection.videoOrientation = .portrait
        }
        if lens.isFront, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
    }

    private static func configureVideoOutputSettings(for streams: [BuiltLensStream]) {
        for stream in streams {
            let available = stream.videoOutput.availableVideoPixelFormatTypes
            if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                stream.videoOutput.videoSettings = [
                    kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange)
                ]
            } else if available.contains(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange) {
                stream.videoOutput.videoSettings = [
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
