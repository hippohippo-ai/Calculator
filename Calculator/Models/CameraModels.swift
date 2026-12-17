import Foundation
import AVFoundation

/// Physical camera lenses that the user can select in Settings.
enum CameraLens: String, CaseIterable, Codable, Identifiable, Hashable {
    case backWide
    case backUltraWide
    case backTelephoto
    case front

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .backWide: return "后置广角"
        case .backUltraWide: return "后置超广角"
        case .backTelephoto: return "后置长焦"
        case .front: return "前置"
        }
    }

    /// Short ASCII suffix used in file names, e.g. `IMG_20260101_120000_BackWide.heic`.
    var shortTag: String {
        switch self {
        case .backWide: return "BackWide"
        case .backUltraWide: return "BackUltraWide"
        case .backTelephoto: return "BackTelephoto"
        case .front: return "Front"
        }
    }

    var systemImage: String {
        switch self {
        case .backWide: return "camera"
        case .backUltraWide: return "camera.viewfinder"
        case .backTelephoto: return "camera.macro"
        case .front: return "person.crop.square"
        }
    }

    var isFront: Bool { self == .front }

    var deviceType: AVCaptureDevice.DeviceType {
        switch self {
        case .backWide: return .builtInWideAngleCamera
        case .backUltraWide: return .builtInUltraWideCamera
        case .backTelephoto: return .builtInTelephotoCamera
        case .front: return .builtInWideAngleCamera
        }
    }

    var position: AVCaptureDevice.Position {
        isFront ? .front : .back
    }

    /// Physical lenses expanded from a virtual device, in a deterministic order.
    static func physicalLenses(from deviceType: AVCaptureDevice.DeviceType) -> [CameraLens] {
        switch deviceType {
        case .builtInDualCamera:
            return [.backWide, .backTelephoto]
        case .builtInDualWideCamera:
            return [.backUltraWide, .backWide]
        case .builtInTripleCamera:
            return [.backUltraWide, .backWide, .backTelephoto]
        case .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera:
            return physicalLenses(fromSingleType: deviceType)
        default:
            return []
        }
    }

    private static func physicalLenses(fromSingleType type: AVCaptureDevice.DeviceType) -> [CameraLens] {
        switch type {
        case .builtInWideAngleCamera: return [.backWide, .front]
        case .builtInUltraWideCamera: return [.backUltraWide]
        case .builtInTelephotoCamera: return [.backTelephoto]
        default: return []
        }
    }
}

enum VideoResolution: String, CaseIterable, Codable, Identifiable {
    case p720
    case p1080
    case uhd4K

    var id: String { rawValue }

    var title: String {
        switch self {
        case .p720: return "720p HD"
        case .p1080: return "1080p Full HD"
        case .uhd4K: return "4K UHD"
        }
    }

    var shortTitle: String {
        switch self {
        case .p720: return "720p"
        case .p1080: return "1080p"
        case .uhd4K: return "4K"
        }
    }

    var shortEdge: Int {
        switch self {
        case .p720: return 720
        case .p1080: return 1080
        case .uhd4K: return 2160
        }
    }

    var longEdge: Int {
        switch self {
        case .p720: return 1280
        case .p1080: return 1920
        case .uhd4K: return 3840
        }
    }
}

enum VideoCodec: String, CaseIterable, Codable, Identifiable {
    case hevc
    case h264

    var id: String { rawValue }

    var title: String {
        switch self {
        case .hevc: return "HEVC (H.265)"
        case .h264: return "H.264"
        }
    }

    var avCodec: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }
}

enum PhotoFormat: String, CaseIterable, Codable, Identifiable {
    case heic
    case jpeg

    var id: String { rawValue }

    var title: String {
        switch self {
        case .heic: return "HEIC"
        case .jpeg: return "JPEG"
        }
    }

    var fileExtension: String {
        switch self {
        case .heic: return "heic"
        case .jpeg: return "jpg"
        }
    }
}

/// Snapshot of everything the camera needs. Deliberately independent from UI state.
struct CameraConfiguration: Equatable {
    var resolution: VideoResolution
    var codec: VideoCodec
    var photoFormat: PhotoFormat
    var photoQuality: Double
    /// Captures a real system Live Photo when single-lens and strict silent shutter is
    /// supported; otherwise falls back to a short silent companion clip. Mutually exclusive
    /// with Pro RAW.
    var livePhotoEnabled: Bool
    /// Saves an Apple ProRAW DNG when single-lens, supported by the camera/lens and strict
    /// silent shutter is supported; otherwise falls back to lossless TIFF. Mutually exclusive
    /// with Live.
    var proRAWEnabled: Bool
    var recordAudio: Bool
    var hapticsEnabled: Bool
    var indicatorEnabled: Bool

    static let `default` = CameraConfiguration(
        resolution: .p1080,
        codec: .hevc,
        photoFormat: .heic,
        photoQuality: 0.92,
        livePhotoEnabled: false,
        proRAWEnabled: false,
        recordAudio: false,
        hapticsEnabled: true,
        indicatorEnabled: false
    )

}

/// Actual capture pipeline selected for this camera session after hardware, format and
/// strict-silence checks. Real system modes require `AVCapturePhotoOutput` with shutter
/// sound suppression guaranteed; everything else stays on the legacy silent pipeline.
enum CameraPhotoCaptureMode: String, Equatable {
    /// Video frame grab encoded as HEIC/JPEG.
    case standard
    /// Fallback Live mode: still frame plus a short silent `_Live.mp4` clip.
    case legacyLiveClip
    /// Fallback Pro RAW mode: lossless TIFF from a video frame.
    case legacyLosslessTIFF
    /// Real system Live Photo: `AVCapturePhotoOutput` still plus paired `_Live.mov`.
    case systemLivePhoto
    /// Real Apple ProRAW: DNG from `AVCapturePhotoOutput`.
    case appleProRAW

    var isSystemCapture: Bool {
        self == .systemLivePhoto || self == .appleProRAW
    }

    /// Extension of the raw photo file written under `.work/camera`.
    func photoFileExtension(for configuration: CameraConfiguration) -> String {
        switch self {
        case .appleProRAW:
            return "dng"
        case .legacyLosslessTIFF:
            return "tiff"
        case .standard, .legacyLiveClip, .systemLivePhoto:
            return configuration.photoFormat.fileExtension
        }
    }
}

/// Raw camera output waiting to be encrypted and imported by `VaultRepository`.
struct PendingCameraMedia {
    let mediaType: VaultMediaKind
    let fileURL: URL
    let lens: CameraLens?
    let recordedAt: Date
    /// Optional companion clip that accompanies a Live-mode photo: a system-paired `.mov`
    /// for real Live Photos, or a short `.mp4` clip for the silent fallback.
    var liveClipURL: URL? = nil
}

enum CameraError: LocalizedError, Equatable {
    case permissionDenied
    case noCameraAvailable
    case configurationFailed(String)
    case multiCamUnsupported
    case hardwareCostExceeded
    case recordingFailed(String)
    case photoFailed
    case writeFailed(String)
    case notReady
    case cancelled

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未获得相机权限，无法使用隐蔽相机。请前往系统“设置”中允许访问相机。"
        case .noCameraAvailable:
            return "当前设备没有可用的相机镜头。"
        case .configurationFailed(let detail):
            return "相机启动失败：\(detail)"
        case .multiCamUnsupported:
            return "当前镜头组合不受本机硬件支持，无法同时开启双摄。"
        case .hardwareCostExceeded:
            return "双摄硬件负载超出限制，已自动停止。请在设置中降低分辨率或只选择一个镜头。"
        case .recordingFailed(let detail):
            return "录像失败：\(detail)"
        case .photoFailed:
            return "拍照失败，请重试。"
        case .writeFailed(let detail):
            return "写入拍摄文件失败：\(detail)"
        case .notReady:
            return "相机尚未就绪，请稍后再试。"
        case .cancelled:
            return "操作已取消。"
        }
    }
}
