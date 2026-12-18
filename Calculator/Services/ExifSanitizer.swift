import Foundation
import ImageIO
import UniformTypeIdentifiers

enum ExifSanitizer {
    private static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "heic", "heif", "png", "tif", "tiff"
    ]

    /// Strips common raster image metadata (GPS, EXIF, EXIF auxiliary, IPTC, TIFF and
    /// maker-specific dictionaries) in place while preserving pixel orientation and color
    /// space. ProRAW DNG and other raw formats are intentionally skipped so the original
    /// sensor data stays usable. Returns `true` when the file is safe to export (sanitized
    /// or intentionally skipped), and `false` when a supported image could not be sanitized
    /// and must not be exported.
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
            kCGImagePropertyExifAuxDictionary: NSNull(),
            kCGImagePropertyIPTCDictionary: NSNull(),
            kCGImagePropertyTIFFDictionary: NSNull(),
            kCGImagePropertyMakerAppleDictionary: NSNull()
        ]
        if let orientation = sourceProps[kCGImagePropertyOrientation] {
            cleanProps[kCGImagePropertyOrientation] = orientation
        }
        if ["jpg", "jpeg", "jpe", "heic", "heif"].contains(ext) {
            cleanProps[kCGImageDestinationLossyCompressionQuality] = 0.94
        }

        // ImageIO can read some containers (for example a WebP saved with a .jpg
        // extension) that it cannot encode. In that case transcode the decoded pixels with
        // a writable format that matches the file extension so the export still carries
        // zero source metadata and stays consistent with its name.
        let originalType = typeIdentifier as String
        var output = encode(cgImage, typeIdentifier: typeIdentifier, properties: cleanProps)
        if output == nil {
            let fallbackType: String
            switch ext {
            case "png":
                fallbackType = UTType.png.identifier
            case "heic", "heif":
                fallbackType = UTType.heic.identifier
            case "tif", "tiff":
                fallbackType = UTType.tiff.identifier
            default:
                fallbackType = UTType.jpeg.identifier
            }
            if fallbackType != originalType {
                var fallbackProps = cleanProps
                if fallbackType == UTType.jpeg.identifier || fallbackType == UTType.heic.identifier {
                    fallbackProps[kCGImageDestinationLossyCompressionQuality] = 0.94
                }
                output = encode(
                    cgImage,
                    typeIdentifier: fallbackType as CFString,
                    properties: fallbackProps
                )
            }
        }
        guard let output = output else { return false }

        do {
            try SecureFileStore.writeProtected(output, to: fileURL)
            return true
        } catch {
            return false
        }
    }

    private static func encode(
        _ image: CGImage,
        typeIdentifier: CFString,
        properties: [CFString: Any]
    ) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data as CFMutableData,
            typeIdentifier,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }
}
