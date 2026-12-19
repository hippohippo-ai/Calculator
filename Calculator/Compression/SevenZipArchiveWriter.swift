import Foundation
import PLzmaSDK

enum SevenZipWriteError: LocalizedError {
    case emptyArchive
    case openFailed
    case compressFailed
    case missingOutput
    case operationFailed(String)

    var errorDescription: String? {
        switch self {
        case .emptyArchive:
            return "没有可打包的内容。"
        case .openFailed:
            return "无法初始化 7z 编码器。"
        case .compressFailed:
            return "创建加密 7z 失败或已被取消。"
        case .missingOutput:
            return "加密 7z 文件未能生成。"
        case .operationFailed(let detail):
            return "创建加密 7z 失败：\(detail)"
        }
    }
}

/// Thread-safe bridge so `ArchiveExporter.cancelAndCleanup()` can abort an in-flight
/// 7z compression from another queue (the encoder is thread-safe and self-retained).
final class SevenZipWriteControl {
    private let lock = NSLock()
    private weak var encoder: Encoder?

    func attach(_ encoder: Encoder) {
        lock.lock()
        self.encoder = encoder
        lock.unlock()
    }

    func abort() {
        lock.lock()
        let current = encoder
        lock.unlock()
        try? current?.abort()
    }
}

private final class SevenZipProgressBridge: NSObject, EncoderDelegate {
    private let handler: (Double) -> Void

    init(handler: @escaping (Double) -> Void) {
        self.handler = handler
    }

    func encoder(encoder: Encoder, path: String, progress: Double) {
        handler(min(max(progress, 0.0), 1.0))
    }
}

/// Creates a 7z archive with LZMA2 compression, encrypted content and an encrypted header.
/// Without the password, neither file names nor directory structure can be read.
enum SevenZipArchiveWriter {
    /// True when every file in the staging tree is already compressed media. In that case
    /// solid compression is disabled and the level is set to 0 so the encoder spends its
    /// time on AES instead of deflating incompressible data.
    private static func containsOnlyIncompressibleFiles(in directory: URL) -> Bool {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            return false
        }
        var sawFile = false
        for case let url as URL in enumerator {
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory { continue }
            sawFile = true
            let fileExtension = url.pathExtension.lowercased()
            if !ArchiveCompressionPolicy.incompressibleExtensions.contains(fileExtension) {
                return false
            }
        }
        return sawFile
    }

    static func write(
        stagingDirectory: URL,
        archiveURL: URL,
        password: String,
        control: SevenZipWriteControl,
        progress: @escaping (Double) -> Void
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: archiveURL.path) {
            try fm.removeItem(at: archiveURL)
        }
        let topLevel = try fm.contentsOfDirectory(
            at: stagingDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: []
        ).sorted { $0.lastPathComponent < $1.lastPathComponent }
        guard !topLevel.isEmpty else {
            throw SevenZipWriteError.emptyArchive
        }

        do {
            let outputPath = try Path(archiveURL.path)
            let stream = try OutStream(path: outputPath)
            let bridge = SevenZipProgressBridge(handler: progress)
            let encoder = try Encoder(stream: stream, fileType: .sevenZ, method: .LZMA2, delegate: bridge)
            control.attach(encoder)

            try encoder.setPassword(password)
            try encoder.setShouldEncryptContent(true)
            try encoder.setShouldEncryptHeader(true)
            try encoder.setShouldCompressHeader(true)
            try encoder.setShouldCompressHeaderFull(true)
            let onlyIncompressibleMedia = containsOnlyIncompressibleFiles(in: stagingDirectory)
            try encoder.setShouldCreateSolidArchive(!onlyIncompressibleMedia)
            try encoder.setCompressionLevel(onlyIncompressibleMedia ? 0 : 5)
            // Keep archive metadata minimal: no creation/access/modification timestamps.
            try encoder.setShouldStoreCreationTime(false)
            try encoder.setShouldStoreAccessTime(false)
            try encoder.setShouldStoreModificationTime(false)

            // Add each top-level category directory so the archive has no random root folder
            // and empty folders are preserved.
            for url in topLevel {
                let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                let itemPath = try Path(url.path)
                if isDirectory {
                    try encoder.add(path: itemPath, mode: .default)
                } else {
                    try encoder.add(path: itemPath)
                }
            }

            guard try encoder.open() else {
                throw SevenZipWriteError.openFailed
            }
            guard try encoder.compress() else {
                throw SevenZipWriteError.compressFailed
            }
        } catch let error as SevenZipWriteError {
            try? fm.removeItem(at: archiveURL)
            throw error
        } catch {
            try? fm.removeItem(at: archiveURL)
            throw SevenZipWriteError.operationFailed(error.localizedDescription)
        }

        let attributes = try? fm.attributesOfItem(atPath: archiveURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard fm.fileExists(atPath: archiveURL.path), size > 0 else {
            try? fm.removeItem(at: archiveURL)
            throw SevenZipWriteError.missingOutput
        }
        try SecureFileStore.setCompleteProtection(at: archiveURL)
    }
}
