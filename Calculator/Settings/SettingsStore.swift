import Foundation
import Combine

/// User preferences that are not secrets. Contains no passwords or key material.
/// Insecure on purpose only in the sense that these are cosmetic/camera preferences;
/// all secrets live in the Keychain via `PasswordService`.
final class SettingsStore: ObservableObject {
    private enum Keys {
        static let videoResolution = "settings.camera.videoResolution.v1"
        static let videoCodec = "settings.camera.videoCodec.v1"
        static let photoFormat = "settings.camera.photoFormat.v1"
        static let photoQuality = "settings.camera.photoQuality.v1"
        static let livePhotoEnabled = "settings.camera.livePhotoEnabled.v1"
        static let proRAWEnabled = "settings.camera.proRAWEnabled.v1"
        static let recordAudio = "settings.camera.recordAudio.v1"
        static let hapticsEnabled = "settings.camera.hapticsEnabled.v1"
        static let indicatorEnabled = "settings.camera.indicatorEnabled.v1"
        static let selectedLenses = "settings.camera.selectedLenses.v1"
        static let faceIDEnabled = "settings.security.faceIDEnabled.v1"
        static let terminateOnLock = "settings.security.terminateOnLock.v1"
        static let stripMetadataOnExport = "settings.privacy.stripMetadataOnExport.v1"
    }

    private let defaults: UserDefaults

    @Published var videoResolution: VideoResolution {
        didSet { defaults.set(videoResolution.rawValue, forKey: Keys.videoResolution) }
    }

    @Published var videoCodec: VideoCodec {
        didSet { defaults.set(videoCodec.rawValue, forKey: Keys.videoCodec) }
    }

    @Published var photoFormat: PhotoFormat {
        didSet { defaults.set(photoFormat.rawValue, forKey: Keys.photoFormat) }
    }

    @Published var photoQuality: Double {
        didSet {
            let clamped = min(max(photoQuality, 0.4), 1.0)
            if clamped != photoQuality {
                photoQuality = clamped
            }
            defaults.set(photoQuality, forKey: Keys.photoQuality)
        }
    }

    /// Live-style capture: real system Live Photo when single-lens and strict silent
    /// shutter is supported, otherwise a short silent companion clip.
    /// Mutually exclusive with `proRAWEnabled`.
    @Published var livePhotoEnabled: Bool {
        didSet {
            defaults.set(livePhotoEnabled, forKey: Keys.livePhotoEnabled)
            if livePhotoEnabled && proRAWEnabled {
                proRAWEnabled = false
            }
        }
    }

    /// Pro RAW mode: Apple ProRAW DNG when single-lens, supported and strict silent
    /// shutter is available; otherwise lossless TIFF masters.
    /// Mutually exclusive with `livePhotoEnabled`.
    @Published var proRAWEnabled: Bool {
        didSet {
            defaults.set(proRAWEnabled, forKey: Keys.proRAWEnabled)
            if proRAWEnabled && livePhotoEnabled {
                livePhotoEnabled = false
            }
        }
    }

    @Published var recordAudio: Bool {
        didSet { defaults.set(recordAudio, forKey: Keys.recordAudio) }
    }

    @Published var hapticsEnabled: Bool {
        didSet { defaults.set(hapticsEnabled, forKey: Keys.hapticsEnabled) }
    }

    @Published var indicatorEnabled: Bool {
        didSet { defaults.set(indicatorEnabled, forKey: Keys.indicatorEnabled) }
    }

    /// Ordered canonically by `CameraLens.allCases`. At most two entries.
    @Published var selectedLenses: [CameraLens] {
        didSet { defaults.set(selectedLenses.map { $0.rawValue }, forKey: Keys.selectedLenses) }
    }

    /// When true, entering the correct gallery unlock password must be followed by a
    /// successful Face ID check before the vault opens. Hardware support is checked before
    /// this can be turned on; when false (default) the password alone unlocks the vault.
    @Published var faceIDEnabled: Bool {
        didSet { defaults.set(faceIDEnabled, forKey: Keys.faceIDEnabled) }
    }

    /// When true, locking or backgrounding ends by terminating the app process after the
    /// camera drain and vault lock finish. Off by default: self-signed/enterprise builds
    /// may opt in, while App Store builds should keep it off.
    @Published var terminateOnLock: Bool {
        didSet { defaults.set(terminateOnLock, forKey: Keys.terminateOnLock) }
    }

    /// When true (default), exported raster photos have GPS/EXIF/IPTC metadata stripped.
    @Published var stripMetadataOnExport: Bool {
        didSet { defaults.set(stripMetadataOnExport, forKey: Keys.stripMetadataOnExport) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let resolution = defaults.string(forKey: Keys.videoResolution)
            .flatMap(VideoResolution.init(rawValue:)) ?? .p1080
        let codec = defaults.string(forKey: Keys.videoCodec)
            .flatMap(VideoCodec.init(rawValue:)) ?? .hevc
        let photoFormat = defaults.string(forKey: Keys.photoFormat)
            .flatMap(PhotoFormat.init(rawValue:)) ?? .heic
        let storedQuality = defaults.object(forKey: Keys.photoQuality) as? Double ?? 0.92
        let haptics = defaults.object(forKey: Keys.hapticsEnabled) == nil
            ? true
            : defaults.bool(forKey: Keys.hapticsEnabled)
        let indicator = defaults.object(forKey: Keys.indicatorEnabled) == nil
            ? false
            : defaults.bool(forKey: Keys.indicatorEnabled)
        let recordAudio = defaults.object(forKey: Keys.recordAudio) == nil
            ? false
            : defaults.bool(forKey: Keys.recordAudio)
        let storedLive = defaults.object(forKey: Keys.livePhotoEnabled) == nil
            ? false
            : defaults.bool(forKey: Keys.livePhotoEnabled)
        let storedProRAW = defaults.object(forKey: Keys.proRAWEnabled) == nil
            ? false
            : defaults.bool(forKey: Keys.proRAWEnabled)
        // Live and Pro RAW are mutually exclusive; repair any legacy state that has both on.
        let livePhoto = storedLive
        let proRAW = livePhoto ? false : storedProRAW

        let faceID = defaults.bool(forKey: Keys.faceIDEnabled)
        let terminateOnLock = defaults.bool(forKey: Keys.terminateOnLock)
        let stripMetadata = defaults.object(forKey: Keys.stripMetadataOnExport) == nil
            ? true
            : defaults.bool(forKey: Keys.stripMetadataOnExport)
        let storedLensNames = defaults.stringArray(forKey: Keys.selectedLenses) ?? []
        let storedLenses = CameraLens.allCases.filter { storedLensNames.contains($0.rawValue) }
        let lenses = storedLensNames.isEmpty ? [CameraLens.backWide] : Array(storedLenses.prefix(2))

        self.videoResolution = resolution
        self.videoCodec = codec
        self.photoFormat = photoFormat
        self.photoQuality = min(max(storedQuality, 0.4), 1.0)
        self.livePhotoEnabled = livePhoto
        self.proRAWEnabled = proRAW
        self.recordAudio = recordAudio
        self.hapticsEnabled = haptics
        self.indicatorEnabled = indicator
        self.selectedLenses = lenses
        self.faceIDEnabled = faceID
        self.terminateOnLock = terminateOnLock
        self.stripMetadataOnExport = stripMetadata
    }

    var cameraConfiguration: CameraConfiguration {
        CameraConfiguration(
            resolution: videoResolution,
            codec: videoCodec,
            photoFormat: photoFormat,
            photoQuality: photoQuality,
            livePhotoEnabled: livePhotoEnabled,
            proRAWEnabled: proRAWEnabled,
            recordAudio: recordAudio,
            hapticsEnabled: hapticsEnabled,
            indicatorEnabled: indicatorEnabled
        )
    }
}
