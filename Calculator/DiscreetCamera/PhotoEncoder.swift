import Foundation
import AVFoundation
import CoreImage
import UIKit
import ImageIO
import UniformTypeIdentifiers

/// Converts a single video frame into a HEIC, JPEG or lossless TIFF file.
///
/// This is the legacy silent fallback (and the normal photo/dual-camera pipeline): frames
/// come from `AVCaptureVideoDataOutput` → `CVPixelBuffer` → `CIImage` → `CGImage` → image
/// destination. Real system Live Photos and Apple ProRAW are only captured through
/// `SystemPhotoCaptureCoordinator` when shutter sound suppression is guaranteed; Pro RAW
/// fallback mode (`lossless`) writes a lossless TIFF instead of a ProRAW DNG.
enum PhotoEncoder {
    private static let sharedContext = CIContext(options: [.cacheIntermediates: false])

    static func writePhoto(
        from pixelBuffer: CVPixelBuffer,
        format: PhotoFormat,
        quality: Double,
        lossless: Bool = false,
        to destinationURL: URL,
        completion: @escaping (Result<URL, CameraError>) -> Void
    ) {
        let clampedQuality = min(max(quality, 0.4), 1.0)
        DispatchQueue.global(qos: .userInitiated).async {
            let result: Result<URL, CameraError>
            do {
                try SecureFileStore.createDirectory(at: destinationURL.deletingLastPathComponent())
                // The video connection is configured for portrait orientation, so the
                // pixel buffer is already physically rotated upright. Do not rotate again.
                let image = CIImage(cvPixelBuffer: pixelBuffer)
                let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
                guard let cgImage = sharedContext.createCGImage(image, from: image.extent, format: .RGBA8, colorSpace: colorSpace) else {
                    throw CameraError.photoFailed
                }
                if lossless {
                    try encodeLossless(cgImage: cgImage, to: destinationURL)
                } else {
                    try encode(cgImage: cgImage, format: format, quality: clampedQuality, to: destinationURL)
                }
                try SecureFileStore.setCompleteProtection(at: destinationURL)
                result = .success(destinationURL)
            } catch let error as CameraError {
                try? FileManager.default.removeItem(at: destinationURL)
                result = .failure(error)
            } catch {
                try? FileManager.default.removeItem(at: destinationURL)
                result = .failure(.writeFailed(error.localizedDescription))
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    private static func encode(cgImage: CGImage, format: PhotoFormat, quality: Double, to url: URL) throws {
        let uti: CFString
        switch format {
        case .heic: uti = UTType.heic.identifier as CFString
        case .jpeg: uti = UTType.jpeg.identifier as CFString
        }
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil) else {
            throw CameraError.writeFailed("无法创建图片输出文件。")
        }
        let properties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw CameraError.writeFailed("图片编码失败。")
        }
    }

    /// Writes a lossless TIFF (Pro RAW fallback mode). ImageIO's TIFF writer uses lossless
    /// compression and never applies the lossy HEIC/JPEG quantizer.
    private static func encodeLossless(cgImage: CGImage, to url: URL) throws {
        let uti = UTType.tiff.identifier as CFString
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, uti, 1, nil) else {
            throw CameraError.writeFailed("无法创建无损图片输出文件。")
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw CameraError.writeFailed("无损图片编码失败。")
        }
    }
}
