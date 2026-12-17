import Foundation
import UIKit
import AVFoundation
import ImageIO

enum ThumbnailGenerator {
    /// Generates a decrypted-in-memory thumbnail from a temporary plaintext file.
    /// Photos are decoded through ImageIO (honouring EXIF orientation); videos use
    /// `AVAssetImageGenerator` at a frame just after the start.
    static func makeThumbnail(for url: URL, mediaKind: VaultMediaKind, maxPixelSize: CGFloat = 512) -> UIImage? {
        switch mediaKind {
        case .photo:
            return makeImageThumbnail(url: url, maxPixelSize: maxPixelSize)
        case .video:
            return makeVideoThumbnail(url: url, maxPixelSize: maxPixelSize)
        case .document:
            return nil
        }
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

    private static func makeVideoThumbnail(url: URL, maxPixelSize: CGFloat) -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixelSize, height: maxPixelSize)
        let preferredTime = CMTime(seconds: 0.1, preferredTimescale: 600)
        if let image = try? generator.copyCGImage(at: preferredTime, actualTime: nil) {
            return UIImage(cgImage: image)
        }
        if let image = try? generator.copyCGImage(at: .zero, actualTime: nil) {
            return UIImage(cgImage: image)
        }
        return nil
    }
}
