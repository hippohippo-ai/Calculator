import Foundation
import AVFoundation

/// Discovers the device's physical lenses and the exact lens pairs that the hardware
/// allows concurrently, using `AVCaptureDevice.DiscoverySession.supportedMultiCamDeviceSets`.
///
/// Only the four physical lens types used by the UI are mapped. Virtual devices
/// (dual / triple cameras) that may appear in a set are ignored: the app drives physical
/// lenses directly, and a pair is offered only when both physical devices occur together
/// in a supported device set.
final class CameraHardwareService {
    private struct LensPair: Hashable {
        let first: CameraLens
        let second: CameraLens

        init(_ a: CameraLens, _ b: CameraLens) {
            let order = CameraLens.allCases
            let indexA = order.firstIndex(of: a) ?? 0
            let indexB = order.firstIndex(of: b) ?? 0
            if indexA <= indexB {
                first = a
                second = b
            } else {
                first = b
                second = a
            }
        }
    }

    private(set) var availableLenses: [CameraLens] = []

    /// True when the device supports `AVCaptureMultiCamSession` at all.
    let isMultiCamHardwareSupported: Bool

    private var devicesByLens: [CameraLens: AVCaptureDevice] = [:]
    /// For every supported physical pair, the actual device instances that belong to
    /// one shared supported device set (used directly to build a multi-cam session).
    private var pairDevices: [LensPair: [CameraLens: AVCaptureDevice]] = [:]

    init() {
        isMultiCamHardwareSupported = AVCaptureMultiCamSession.isMultiCamSupported
        refresh()
    }

    // MARK: - Queries

    func device(for lens: CameraLens) -> AVCaptureDevice? {
        devicesByLens[lens]
    }

    /// Returns the exact devices to use for the selection. One lens returns the physical
    /// device; two lenses return devices taken from a single supported multi-cam set.
    func devices(for lenses: [CameraLens]) -> [AVCaptureDevice]? {
        if lenses.count == 1 {
            guard let device = devicesByLens[lenses[0]] else { return nil }
            return [device]
        }
        guard lenses.count == 2 else { return nil }
        let pair = LensPair(lenses[0], lenses[1])
        guard lenses[0] != lenses[1],
              let members = pairDevices[pair],
              let first = members[lenses[0]],
              let second = members[lenses[1]] else {
            return nil
        }
        return [first, second]
    }

    func isCompatible(_ first: CameraLens, _ second: CameraLens) -> Bool {
        guard first != second else { return false }
        return pairDevices[LensPair(first, second)] != nil
    }

    /// Physical lenses that can run concurrently with `lens` on this device.
    func compatibleLenses(with lens: CameraLens) -> [CameraLens] {
        guard availableLenses.contains(lens) else { return [] }
        return CameraLens.allCases.filter { other in
            other != lens && availableLenses.contains(other) && isCompatible(lens, other)
        }
    }

    /// Removes unavailable/duplicate/unsupported lenses, keeps at most two, and falls
    /// back to the first available lens when nothing valid remains.
    func sanitizeSelection(_ selection: [CameraLens]) -> [CameraLens] {
        var chosen: [CameraLens] = []
        var visited = Set<CameraLens>()
        for lens in selection {
            guard !visited.contains(lens), availableLenses.contains(lens) else { continue }
            visited.insert(lens)
            if chosen.isEmpty {
                chosen.append(lens)
            } else if chosen.count == 1, let first = chosen.first, isCompatible(first, lens) {
                chosen.append(lens)
            }
            if chosen.count == 2 { break }
        }
        if chosen.isEmpty, let fallback = availableLenses.first {
            chosen = [fallback]
        }
        return chosen
    }

    // MARK: - Discovery

    private func refresh() {
        let deviceTypes: [AVCaptureDevice.DeviceType] = [
            .builtInWideAngleCamera,
            .builtInUltraWideCamera,
            .builtInTelephotoCamera
        ]
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: .unspecified
        )

        var discovered: [CameraLens: AVCaptureDevice] = [:]
        for device in discovery.devices {
            if let lens = Self.lens(for: device), discovered[lens] == nil {
                discovered[lens] = device
            }
        }
        devicesByLens = discovered
        availableLenses = CameraLens.allCases.filter { discovered[$0] != nil }

        var pairs: [LensPair: [CameraLens: AVCaptureDevice]] = [:]
        if isMultiCamHardwareSupported {
            for deviceSet in discovery.supportedMultiCamDeviceSets {
                var members: [CameraLens: AVCaptureDevice] = [:]
                for device in deviceSet {
                    if let lens = Self.lens(for: device), members[lens] == nil {
                        members[lens] = device
                    }
                }
                let lenses = CameraLens.allCases.filter { members[$0] != nil }
                guard lenses.count >= 2 else { continue }
                for i in 0..<lenses.count {
                    for j in (i + 1)..<lenses.count {
                        let pair = LensPair(lenses[i], lenses[j])
                        if pairs[pair] == nil {
                            pairs[pair] = members
                        }
                    }
                }
            }
        }
        pairDevices = pairs
    }

    /// Maps a physical capture device to one of the four selectable lens roles.
    private static func lens(for device: AVCaptureDevice) -> CameraLens? {
        switch device.deviceType {
        case .builtInWideAngleCamera:
            return device.position == .front ? .front : .backWide
        case .builtInUltraWideCamera:
            return device.position == .front ? nil : .backUltraWide
        case .builtInTelephotoCamera:
            return device.position == .front ? nil : .backTelephoto
        default:
            return nil
        }
    }
}
