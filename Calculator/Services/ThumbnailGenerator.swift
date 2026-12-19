import Foundation
import UIKit
import AVFoundation
import ImageIO

struct MediaMetadata {
    var durationSeconds: Double?
    var pixelWidth: Int?
    var pixelHeight: Int?

    init(durationSeconds: Double? = nil, pixelWidth: Int? = nil, pixelHeight: Int? = nil) {
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }
}

private final class MediaMetadataBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = MediaMetadata()

    func update(_ block: (inout MediaMetadata) -> Void) {
        lock.lock()
        block(&value)
        lock.unlock()
    }

    var snapshot: MediaMetadata {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class CGImageBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: CGImage?

    func set(_ image: CGImage) {
        lock.lock()
        value = image
        lock.unlock()
    }

    var snapshot: CGImage? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

enum ThumbnailGenerator {
    /// Reads duration and display dimensions from a plaintext staging file. Photos honor
    /// EXIF orientation; videos use the preferred track transform so stored dimensions
    /// match what the viewer shows.
    static func extractMetadata(
        for url: URL,
        mediaKind: VaultMediaKind,
        shouldCancel: (() -> Bool)? = nil
    ) -> MediaMetadata {
        switch mediaKind {
        case .photo:
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else {
                return MediaMetadata()
            }
            let width = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
            let height = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue
            let orientation = (props[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
            if (5...8).contains(orientation) {
                return MediaMetadata(pixelWidth: height, pixelHeight: width)
            }
            return MediaMetadata(pixelWidth: width, pixelHeight: height)
        case .video:
            let asset = AVURLAsset(url: url)
            let box = MediaMetadataBox()
            let semaphore = DispatchSemaphore(value: 0)
            let task = Task.detached(priority: .userInitiated) {
                defer { semaphore.signal() }
                if let duration = try? await asset.load(.duration) {
                    let seconds = CMTimeGetSeconds(duration)
                    if seconds.isFinite, seconds > 0 {
                        box.update { $0.durationSeconds = seconds }
                    }
                }
                if let tracks = try? await asset.loadTracks(withMediaType: .video),
                   let track = tracks.first,
                   let naturalSize = try? await track.load(.naturalSize),
                   let transform = try? await track.load(.preferredTransform) {
                    let transformed = naturalSize.applying(transform)
                    let width = Int(abs(transformed.width).rounded())
                    let height = Int(abs(transformed.height).rounded())
                    if width > 0, height > 0 {
                        box.update {
                            $0.pixelWidth = width
                            $0.pixelHeight = height
                        }
                    }
                }
            }
            let deadline = Date().addingTimeInterval(5.0)
            while semaphore.wait(timeout: .now() + 0.1) == .timedOut {
                if shouldCancel?() == true || Date() >= deadline {
                    task.cancel()
                    break
                }
            }
            return box.snapshot
        case .document:
            return MediaMetadata()
        }
    }

    /// Generates a decrypted-in-memory thumbnail from a temporary plaintext file.
    /// Photos are decoded through ImageIO (honouring EXIF orientation); videos use
    /// `AVAssetImageGenerator` at a frame just after the start.
    static func makeThumbnail(
        for url: URL,
        mediaKind: VaultMediaKind,
        maxPixelSize: CGFloat = 512,
        shouldCancel: (() -> Bool)? = nil
    ) -> UIImage? {
        switch mediaKind {
        case .photo:
            return makeImageThumbnail(url: url, maxPixelSize: maxPixelSize)
        case .video:
            return makeVideoThumbnail(url: url, maxPixelSize: maxPixelSize, shouldCancel: shouldCancel)
        case .document:
            return nil
        }
    }

    /// Generates a photo thumbnail directly from in-memory encoded image data.
    static func makePhotoThumbnail(from data: Data, maxPixelSize: CGFloat = 512) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private static func makeImageThumbnail(url: URL, maxPixelSize: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        // ProRAW DNG files carry a processed preview; prefer it, then fall back to a
        // thumbnail rendered from the full RAW pixels.
        if url.pathExtension.lowercased() == "dng" {
            let embeddedOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, embeddedOptions as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    private static func makeVideoThumbnail(
        url: URL,
        maxPixelSize: CGFloat,
        shouldCancel: (() -> Bool)? = nil
    ) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let preferredTime = CMTime(seconds: 0.1, preferredTimescale: 600)
        let box = CGImageBox()
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task.detached(priority: .userInitiated) {
            defer { semaphore.signal() }
            if let result = try? await generator.image(at: preferredTime) {
                box.set(result.image)
                return
            }
            if let result = try? await generator.image(at: .zero) {
                box.set(result.image)
            }
        }
        let deadline = Date().addingTimeInterval(5.0)
        while semaphore.wait(timeout: .now() + 0.1) == .timedOut {
            if shouldCancel?() == true || Date() >= deadline {
                task.cancel()
                break
            }
        }
        guard let cgImage = box.snapshot else { return nil }
        return UIImage(cgImage: cgImage)
    }
}
