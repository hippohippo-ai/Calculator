import Foundation
import ImageIO

enum ExifSanitizer {
    private static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "heic", "heif", "png", "tif", "tiff"
    ]

    /// Strips common raster image metadata (GPS, EXIF, IPTC and maker-specific dictionaries)
    /// in place while preserving pixel orientation and color space. ProRAW DNG and other raw
    /// formats are intentionally skipped so the original sensor data stays usable.
    /// Returns `true` when the file is safe to export (sanitized or intentionally skipped),
    /// and `false` when a supported image could not be sanitized and must not be exported.
    static func sanitizeInPlaceIfSupported(at fileURL: URL) -> Bool {
        let ext = fileURL.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return true }

        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
              let typeIdentifier = CGImageSourceGetType(source),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return false
        }

        let sourceProps = (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]) ?? [:]
        var cleanProps: [CFString: Any] = [
            kCGImagePropertyGPSDictionary: NSNull(),
            kCGImagePropertyExifDictionary: NSNull(),
            kCGImagePropertyIPTCDictionary: NSNull(),
            kCGImagePropertyMakerAppleDictionary: NSNull()
        ]
        if let orientation = sourceProps[kCGImagePropertyOrientation] {
            cleanProps[kCGImagePropertyOrientation] = orientation
        }
        if ["jpg", "jpeg", "jpe", "heic", "heif"].contains(ext) {
            cleanProps[kCGImageDestinationLossyCompressionQuality] = 0.94
        }

        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data as CFMutableData, typeIdentifier, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, cgImage, cleanProps as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return false }

        do {
            try SecureFileStore.writeProtected(data as Data, to: fileURL)
            return true
        } catch {
            return false
        }
    }
}
