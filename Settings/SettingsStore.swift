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
        static let recordAudio = "settings.camera.recordAudio.v1"
        static let hapticsEnabled = "settings.camera.hapticsEnabled.v1"
        static let indicatorEnabled = "settings.camera.indicatorEnabled.v1"
        static let selectedLenses = "settings.camera.selectedLenses.v1"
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
                return
            }
            defaults.set(photoQuality, forKey: Keys.photoQuality)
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

        let storedLensNames = defaults.stringArray(forKey: Keys.selectedLenses) ?? []
        let storedLenses = CameraLens.allCases.filter { storedLensNames.contains($0.rawValue) }
        let lenses = storedLensNames.isEmpty ? [CameraLens.backWide] : Array(storedLenses.prefix(2))

        self.videoResolution = resolution
        self.videoCodec = codec
        self.photoFormat = photoFormat
        self.photoQuality = min(max(storedQuality, 0.4), 1.0)
        self.recordAudio = recordAudio
        self.hapticsEnabled = haptics
        self.indicatorEnabled = indicator
        self.selectedLenses = lenses
    }

    var cameraConfiguration: CameraConfiguration {
        CameraConfiguration(
            resolution: videoResolution,
            codec: videoCodec,
            photoFormat: photoFormat,
            photoQuality: photoQuality,
            recordAudio: recordAudio,
            hapticsEnabled: hapticsEnabled,
            indicatorEnabled: indicatorEnabled
        )
    }
}
