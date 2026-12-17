import Foundation
import AVFoundation

/// Chooses capture formats for one or two lenses.
///
/// Single lens: targets the requested resolution at 30 fps, preferring non-binned formats.
/// Two lenses: caps at 1080p / 30 fps and walks this ladder until a plan fits the hardware
/// budget (checked after commit by `CameraSessionBuilder`):
///   1080p binned → 1080p → 720p binned → 720p
enum CameraFormatPlanner {
    struct LensFormatPlan {
        let lens: CameraLens
        let device: AVCaptureDevice
        let format: AVCaptureDevice.Format
        let resolution: VideoResolution
    }

    struct Plan {
        let lenses: [LensFormatPlan]
        let effectiveResolution: VideoResolution
        let usesBinnedFormats: Bool
    }

    static let frameDuration = CMTime(value: 1, timescale: 30)

    static func plans(
        for devices: [(lens: CameraLens, device: AVCaptureDevice)],
        configuration: CameraConfiguration
    ) -> [Plan] {
        guard !devices.isEmpty else { return [] }

        if devices.count == 1 {
            let entry = devices[0]
            guard let format = bestSingleFormat(for: entry.device, requested: configuration.resolution) else {
                return []
            }
            let dims = dimensions(of: format)
            let resolution = standardResolution(for: dims) ?? configuration.resolution
            let lensPlan = LensFormatPlan(lens: entry.lens, device: entry.device, format: format, resolution: resolution)
            return [Plan(lenses: [lensPlan], effectiveResolution: resolution, usesBinnedFormats: format.isVideoBinned)]
        }

        if devices.count == 2 {
            // Dual-camera mode never exceeds 1080p 30fps; 4K requests are automatically
            // clamped to 1080p and clearly noted in Settings.
            let requested: VideoResolution = configuration.resolution == .uhd4K ? .p1080 : configuration.resolution
            let ladder: [VideoResolution] = requested == .p1080 ? [.p1080, .p720] : [.p720]
            var result: [Plan] = []
            for rung in ladder {
                for binned in [true, false] {
                    var entries: [LensFormatPlan] = []
                    var complete = true
                    for entry in devices {
                        guard let format = exactMultiCamFormat(device: entry.device, resolution: rung, binned: binned) else {
                            complete = false
                            break
                        }
                        entries.append(LensFormatPlan(lens: entry.lens, device: entry.device, format: format, resolution: rung))
                    }
                    if complete {
                        result.append(Plan(lenses: entries, effectiveResolution: rung, usesBinnedFormats: binned))
                    }
                }
            }
            return result
        }

        return []
    }

    // MARK: - Helpers

    static func supports30fps(_ format: AVCaptureDevice.Format) -> Bool {
        format.videoSupportedFrameRateRanges.contains { range in
            range.minFrameRate <= 30.001 && range.maxFrameRate >= 29.999
        }
    }

    private static func dimensions(of format: AVCaptureDevice.Format) -> CMVideoDimensions {
        CMVideoFormatDescriptionGetDimensions(format.formatDescription)
    }

    private static func standardResolution(for dims: CMVideoDimensions) -> VideoResolution? {
        let shortEdge = Int(min(dims.width, dims.height))
        let longEdge = Int(max(dims.width, dims.height))
        return VideoResolution.allCases.first { $0.shortEdge == shortEdge && $0.longEdge == longEdge }
    }

    private static func maxFrameRate(_ format: AVCaptureDevice.Format) -> Float64 {
        format.videoSupportedFrameRateRanges.map { $0.maxFrameRate }.max() ?? Float64.greatestFiniteMagnitude
    }

    private static func pixelCount(_ format: AVCaptureDevice.Format) -> Int64 {
        let dims = dimensions(of: format)
        return Int64(dims.width) * Int64(dims.height)
    }

    private static func exactMultiCamFormat(
        device: AVCaptureDevice,
        resolution: VideoResolution,
        binned: Bool
    ) -> AVCaptureDevice.Format? {
        let candidates = device.formats.filter { format in
            guard supports30fps(format), format.isMultiCamSupported else { return false }
            let dims = dimensions(of: format)
            let shortEdge = Int(min(dims.width, dims.height))
            let longEdge = Int(max(dims.width, dims.height))
            guard shortEdge == resolution.shortEdge, longEdge == resolution.longEdge else { return false }
            return format.isVideoBinned == binned
        }
        return candidates.min { maxFrameRate($0) < maxFrameRate($1) }
    }

    private static func bestSingleFormat(for device: AVCaptureDevice, requested: VideoResolution) -> AVCaptureDevice.Format? {
        let supported = device.formats.filter { supports30fps($0) }
        guard !supported.isEmpty else { return nil }

        let exact = supported.filter { format in
            let dims = dimensions(of: format)
            let shortEdge = Int(min(dims.width, dims.height))
            let longEdge = Int(max(dims.width, dims.height))
            return shortEdge == requested.shortEdge && longEdge == requested.longEdge
        }
        if !exact.isEmpty {
            return exact.min { a, b in
                if a.isVideoBinned != b.isVideoBinned {
                    return !a.isVideoBinned // Prefer full-quality non-binned for a single lens.
                }
                return maxFrameRate(a) < maxFrameRate(b)
            }
        }

        // No exact 16:9 format at the requested resolution: choose the nearest usable format.
        let targetPixels = Int64(requested.shortEdge) * Int64(requested.longEdge)
        let sixteenNine = supported.filter { format in
            let dims = dimensions(of: format)
            let shortSide = Double(min(dims.width, dims.height))
            let longSide = Double(max(dims.width, dims.height))
            guard shortSide > 0 else { return false }
            return abs((longSide / shortSide) - (16.0 / 9.0)) < 0.06
        }
        let pool = sixteenNine.isEmpty ? supported : sixteenNine
        return pool.min { a, b in
            let distanceA = abs(pixelCount(a) - targetPixels)
            let distanceB = abs(pixelCount(b) - targetPixels)
            if distanceA != distanceB { return distanceA < distanceB }
            let rateA = maxFrameRate(a)
            let rateB = maxFrameRate(b)
            if rateA != rateB { return rateA < rateB }
            return !a.isVideoBinned && b.isVideoBinned
        }
    }
}
