import Foundation
import ZipArchive

enum ZipArchiveWriteError: LocalizedError, Equatable {
    case emptyArchive
    case openFailed
    case cancelled
    case failed
    case missingOutput

    var errorDescription: String? {
        switch self {
        case .emptyArchive:
            return "没有可打包的内容。"
        case .openFailed:
            return "无法创建 ZIP 归档流。"
        case .cancelled:
            return "导出已取消。"
        case .failed:
            return "创建 ZIP 失败。"
        case .missingOutput:
            return "ZIP 文件未能生成。"
        }
    }
}

/// Creates a ZIP from the protected staging tree using `SSZipArchive`.
/// With a password, file entries use AES-256; with `nil`, the ZIP is a plain unencrypted
/// archive. Entries are written one by one so cancellation can stop between files and
/// explicit folder entries preserve empty folders from the export plan.
enum ZipArchiveWriter {
    static func write(
        stagingDirectory: URL,
        archiveURL: URL,
        password: String?,
        shouldCancel: () -> Bool,
        progress: @escaping (Double) -> Void
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: archiveURL.path) {
            try fm.removeItem(at: archiveURL)
        }
        if shouldCancel() {
            throw ZipArchiveWriteError.cancelled
        }
        guard let enumerator = fm.enumerator(
            at: stagingDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [],
            errorHandler: { _, _ in true }
        ) else {
            throw ZipArchiveWriteError.emptyArchive
        }

        let rootPath = stagingDirectory.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        var directoryEntries: [(url: URL, relativePath: String)] = []
        var fileEntries: [(url: URL, relativePath: String)] = []

        for case let url as URL in enumerator {
            let fullPath = url.standardizedFileURL.path
            guard fullPath.hasPrefix(prefix) else { continue }
            let relativePath = String(fullPath.dropFirst(prefix.count))
            guard !relativePath.isEmpty else { continue }
            let isDirectory = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                let children = (try? fm.contentsOfDirectory(atPath: fullPath)) ?? []
                if children.isEmpty {
                    directoryEntries.append((url, relativePath))
                }
            } else {
                fileEntries.append((url, relativePath))
            }
        }

        directoryEntries.sort { $0.relativePath < $1.relativePath }
        fileEntries.sort { $0.relativePath < $1.relativePath }
        let total = directoryEntries.count + fileEntries.count
        guard total > 0 else {
            throw ZipArchiveWriteError.emptyArchive
        }

        let archive = SSZipArchive(path: archiveURL.path)
        guard archive.open() else {
            throw ZipArchiveWriteError.openFailed
        }

        var processed = 0
        do {
            for entry in directoryEntries {
                if shouldCancel() {
                    throw ZipArchiveWriteError.cancelled
                }
                // `writeFolder` appends the trailing slash itself. `SSZipArchive` never uses
                // AES for folder entries (it falls back to ZipCrypto when given a password),
                // so empty folders are written unencrypted in both plain and encrypted ZIPs.
                // They carry no data, and mixing ZipCrypto with AES-256 file entries in one
                // archive makes some extractors reject the correct password.
                guard archive.writeFolder(
                    atPath: entry.url.path,
                    withFolderName: entry.relativePath,
                    withPassword: nil
                ) else {
                    throw ZipArchiveWriteError.failed
                }
                processed += 1
                progress(Double(processed) / Double(total))
            }

            for entry in fileEntries {
                if shouldCancel() {
                    throw ZipArchiveWriteError.cancelled
                }
                let fileExtension = entry.url.pathExtension.lowercased()
                let storesUncompressed = ArchiveCompressionPolicy.incompressibleExtensions
                    .contains(fileExtension)
                let level: Int32 = storesUncompressed ? 0 : -1
                guard archive.writeFile(
                    atPath: entry.url.path,
                    withFileName: entry.relativePath,
                    compressionLevel: level,
                    password: password,
                    aes: password != nil
                ) else {
                    throw ZipArchiveWriteError.failed
                }
                processed += 1
                progress(Double(processed) / Double(total))
            }
        } catch {
            _ = archive.close()
            try? fm.removeItem(at: archiveURL)
            throw error
        }

        guard archive.close() else {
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
