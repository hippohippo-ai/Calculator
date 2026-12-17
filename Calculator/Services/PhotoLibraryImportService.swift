import Foundation
import Photos
import PhotosUI
import UniformTypeIdentifiers

/// Imports items returned by `PHPickerViewController` without needing photo library
/// read/write permission. Files are streamed to a protected staging directory, encrypted
/// by `VaultRepository`, and the staging copy is always removed afterwards.
enum PhotoLibraryImportService {
    private struct StagedCopy {
        let fileURL: URL
        let displayName: String
        let creationDate: Date?
        let directory: URL
    }

    private enum ImportError: LocalizedError {
        case noSupportedRepresentation
        case emptyFile

        var errorDescription: String? {
            switch self {
            case .noSupportedRepresentation: return "无法读取该相册项目。"
            case .emptyFile: return "文件为空。"
            }
        }
    }

    static func importResults(
        _ results: [PHPickerResult],
        repository: VaultRepository,
        progress: @escaping (Double?, String) -> Void
    ) async -> PhotoImportSummary {
        let total = results.count
        guard total > 0 else {
            return PhotoImportSummary(importedItems: [], failedCount: 0, assetIdentifiers: [])
        }
        var importedItems: [VaultItem] = []
        var assetIdentifiers: [String] = []
        var failedCount = 0
        let fm = FileManager.default

        for (index, result) in results.enumerated() {
            if Task.isCancelled { break }
            let base = Double(index) / Double(total)
            let step = 1.0 / Double(total)
            report(progress, base + step * 0.05, "正在读取第 \(index + 1)/\(total) 个相册项目…")

            let staged: StagedCopy?
            do {
                staged = try await stageItem(provider: result.itemProvider, stagingRoot: repository.paths.stagingDirectory)
            } catch {
                staged = nil
            }
            guard let stagedCopy = staged else {
                failedCount += 1
                report(progress, base + step, "第 \(index + 1)/\(total) 个项目读取失败，已跳过。")
                continue
            }
            defer { try? fm.removeItem(at: stagedCopy.directory) }
            if Task.isCancelled { break }

            let kind = FileClassifier.classify(fileExtension: stagedCopy.fileURL.pathExtension)
            report(progress, base + step * 0.4, "正在加密保存第 \(index + 1)/\(total) 个项目…")
            do {
                let item = try await importViaRepository(
                    repository: repository,
                    sourceURL: stagedCopy.fileURL,
                    originalName: stagedCopy.displayName,
                    mediaKind: kind,
                    lensTag: nil,
                    recordedAt: stagedCopy.creationDate ?? Date()
                )
                importedItems.append(item)
                if let identifier = result.assetIdentifier, !identifier.isEmpty {
                    assetIdentifiers.append(identifier)
                }
            } catch {
                failedCount += 1
            }
            report(progress, base + step, "已处理 \(index + 1)/\(total) 个相册项目")
        }

        return PhotoImportSummary(
            importedItems: importedItems,
            failedCount: failedCount,
            assetIdentifiers: assetIdentifiers
        )
    }

    // MARK: - Staging

    private static func stageItem(provider: NSItemProvider, stagingRoot: URL) async throws -> StagedCopy? {
        guard let typeIdentifier = preferredTypeIdentifier(for: provider) else {
            return nil
        }
        // Resolve the extension before entering the @Sendable loadFileRepresentation
        // closure so the non-Sendable NSItemProvider itself is never captured there.
        let providerExtension = provider.registeredTypeIdentifiers
            .compactMap { UTType($0)?.preferredFilenameExtension }
            .first ?? "bin"
        let fm = FileManager.default
        try SecureFileStore.createDirectory(at: stagingRoot)
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try SecureFileStore.createDirectory(at: directory)

        do {
            let staged = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<StagedCopy?, Error>) in
                provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                    if let error = error {
                        continuation.resume(throwing: error)
                        return
                    }
                    guard let url = url else {
                        continuation.resume(returning: nil)
                        return
                    }
                    do {
                        let copied = try copyIntoStaging(source: url, providerExtension: providerExtension, directory: directory)
                        continuation.resume(returning: copied)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            if staged == nil {
                try? fm.removeItem(at: directory)
            }
            return staged
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    private static func copyIntoStaging(source: URL, providerExtension: String, directory: URL) throws -> StagedCopy {
        let rawName = source.lastPathComponent
        let baseName = rawName.isEmpty ? "相册项目_\(UUID().uuidString.prefix(6)).\(providerExtension)" : rawName
        var safeName = FileNames.sanitizedFileName(baseName, fallback: "相册项目.\(providerExtension)")
        if (safeName as NSString).pathExtension.isEmpty {
            safeName = "\(safeName).\(providerExtension)"
        }
        let destination = directory.appendingPathComponent(safeName)
        let creationDate = (try? source.resourceValues(forKeys: [.creationDateKey]))?.creationDate
        let values = try source.resourceValues(forKeys: [.fileSizeKey])
        if let size = values.fileSize, size <= 0 {
            throw ImportError.emptyFile
        }
        try SecureFileStore.copyProtected(from: source, to: destination)
        return StagedCopy(
            fileURL: destination,
            displayName: safeName,
            creationDate: creationDate,
            directory: directory
        )
    }

    private static func preferredTypeIdentifier(for provider: NSItemProvider) -> String? {
        let identifiers = provider.registeredTypeIdentifiers
        if let movie = identifiers.first(where: { UTType($0)?.conforms(to: .movie) == true }) {
            return movie
        }
        if let image = identifiers.first(where: { UTType($0)?.conforms(to: .image) == true }) {
            return image
        }
        return identifiers.first
    }

    // MARK: - Repository bridge & progress

    private static func importViaRepository(
        repository: VaultRepository,
        sourceURL: URL,
        originalName: String,
        mediaKind: VaultMediaKind,
        lensTag: String?,
        recordedAt: Date
    ) async throws -> VaultItem {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VaultItem, Error>) in
            repository.importFileAsync(
                sourceURL: sourceURL,
                originalName: originalName,
                mediaKind: mediaKind,
                source: .photoLibrary,
                folderID: nil,
                lensTag: lensTag,
                recordedAt: recordedAt
            ) { result in
                continuation.resume(with: result)
            }
        }
    }

    private static func report(_ progress: @escaping (Double?, String) -> Void, _ fraction: Double?, _ message: String) {
        DispatchQueue.main.async {
            progress(fraction, message)
        }
    }
}
