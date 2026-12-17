import Foundation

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
