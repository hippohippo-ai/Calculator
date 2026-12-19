import Foundation
import ImageIO
import AVFoundation

/// Single source of truth for routing imported files into the three vault categories.
enum FileClassifier {
    static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "png", "heic", "heif", "gif", "bmp", "tiff", "tif",
        "webp", "raw", "dng", "cr2", "cr3", "nef", "arw", "raf", "rw2", "orf", "srw", "avif"
    ]

    static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "3gp", "3g2", "avi", "mkv", "ts", "mts", "m2ts",
        "mpg", "mpeg", "wmv", "flv", "webm"
    ]

    static func classify(fileExtension: String) -> VaultMediaKind {
        let lowered = fileExtension.lowercased()
        if photoExtensions.contains(lowered) { return .photo }
        if videoExtensions.contains(lowered) { return .video }
        return .document
    }

    static func classify(url: URL) -> VaultMediaKind {
        classify(fileExtension: url.pathExtension)
    }

    static func classify(fileName: String) -> VaultMediaKind {
        classify(fileExtension: (fileName as NSString).pathExtension)
    }

    static func category(for kind: VaultMediaKind) -> VaultCategory {
        kind.category
    }
}

enum FileNames {
    private static let timestampFormat = "yyyyMMdd_HHmmss"

    static func timestamp(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = timestampFormat
        return formatter.string(from: date)
    }

    static func cameraBaseName(mediaType: VaultMediaKind, lens: CameraLens?, sequence: Int? = nil, date: Date = Date()) -> String {
        let prefix: String
        switch mediaType {
        case .photo: prefix = "IMG"
        case .video: prefix = "VID"
        case .document: prefix = "FILE"
        }
        let stamp = timestamp(for: date)
        var name = "\(prefix)_\(stamp)"
        if let sequence = sequence {
            name += "_\(sequence)"
        }
        if let lens = lens {
            name += "_\(lens.shortTag)"
        }
        return name
    }

    /// Makes a display name safe for UI and export paths while preserving the extension.
    static func sanitizedFileName(_ raw: String, fallback: String = "未命名文件") -> String {
        let lastComponent = (raw as NSString).lastPathComponent
        let trimmed = lastComponent.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? fallback : trimmed
        var safe = ""
        for scalar in candidate.unicodeScalars {
            if CharacterSet.controlCharacters.contains(scalar) || scalar == "/" || scalar == "\\" || scalar == ":" {
                safe.append("_")
            } else {
                safe.unicodeScalars.append(scalar)
            }
        }
        if safe.isEmpty || safe == "." || safe == ".." {
            return fallback
        }
        if safe.count > 180 {
            let ext = (safe as NSString).pathExtension
            let stem = (safe as NSString).deletingPathExtension
            let limit = max(1, 180 - (ext.isEmpty ? 0 : ext.count + 1))
            let shortened = String(stem.prefix(limit))
            return ext.isEmpty ? shortened : "\(shortened).\(ext)"
        }
        return safe
    }
}

/// Reads a media file's real capture time from its own metadata, without needing photo
/// library permission. Used for imported items and recovered camera files so date sorting
/// reflects when the media was captured, not when it was imported.
enum MediaCaptureDateReader {
    private static let exifDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter
    }()

    static func captureDate(for url: URL, kind: VaultMediaKind) async -> Date? {
        switch kind {
        case .photo:
            if let source = CGImageSourceCreateWithURL(url as CFURL, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
                if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any],
                   let raw = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
                   let date = exifDateFormatter.date(from: raw) {
                    return date
                }
                if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
                   let raw = tiff[kCGImagePropertyTIFFDateTime] as? String,
                   let date = exifDateFormatter.date(from: raw) {
                    return date
                }
            }
            return fileDateFallback(url)
        case .video:
            let asset = AVURLAsset(url: url)
            if let item = try? await asset.load(.creationDate),
               let date = try? await item.load(.dateValue) {
                return date
            }
            return fileDateFallback(url)
        case .document:
            return fileDateFallback(url)
        }
    }

    static func fileDateFallback(_ url: URL) -> Date? {
        let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .creationDateKey])
        return values?.contentModificationDate ?? values?.creationDate
    }
}
