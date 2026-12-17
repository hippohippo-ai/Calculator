import Foundation
import ZipArchive

enum ZipArchiveWriteError: LocalizedError {
    case emptyArchive
    case failed
    case missingOutput

    var errorDescription: String? {
        switch self {
        case .emptyArchive:
            return "没有可打包的内容。"
        case .failed:
            return "创建加密 ZIP 失败。"
        case .missingOutput:
            return "加密 ZIP 文件未能生成。"
        }
    }
}

/// Creates an AES-encrypted ZIP from the protected staging tree using `SSZipArchive`.
/// Levels/files are recursively collected by the library; an explicit entry count guard
/// prevents reporting success for a truly empty directory.
enum ZipArchiveWriter {
    static func write(
        stagingDirectory: URL,
        archiveURL: URL,
        password: String,
        progress: @escaping (Double) -> Void
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: archiveURL.path) {
            try fm.removeItem(at: archiveURL)
        }
        let subpaths = (try? fm.subpathsOfDirectory(atPath: stagingDirectory.path)) ?? []
        guard !subpaths.isEmpty else {
            throw ZipArchiveWriteError.emptyArchive
        }

        let success = SSZipArchive.createZipFile(
            atPath: archiveURL.path,
            withContentsOfDirectory: stagingDirectory.path,
            keepParentDirectory: false,
            compressionLevel: -1,
            password: password,
            aes: true,
            progressHandler: { entryNumber, total in
                guard total > 0 else { return }
                let fraction = Double(entryNumber) / Double(total)
                progress(min(max(fraction, 0.0), 1.0))
            }
        )
        guard success else {
            try? fm.removeItem(at: archiveURL)
            throw ZipArchiveWriteError.failed
        }
        let attributes = try? fm.attributesOfItem(atPath: archiveURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard fm.fileExists(atPath: archiveURL.path), size > 0 else {
            try? fm.removeItem(at: archiveURL)
            throw ZipArchiveWriteError.missingOutput
        }
        try SecureFileStore.setCompleteProtection(at: archiveURL)
    }
}
