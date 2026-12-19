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
        let liveVideoURL: URL?
        /// True when the provider advertised a Live Photo, even if its paired movie could
        /// not be staged and only the still image was copied.
        let wasLivePhoto: Bool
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
        var partialLiveFailureCount = 0
        let fm = FileManager.default
        let initialPaths = repository.currentPaths()
        let profile = initialPaths.profile
        let stagingRoot = initialPaths.stagingDirectory

        for (index, result) in results.enumerated() {
            if Task.isCancelled { break }
            let base = Double(index) / Double(total)
            let step = 1.0 / Double(total)
            report(progress, base + step * 0.05, "正在读取第 \(index + 1)/\(total) 个相册项目…")

            let staged: StagedCopy?
            do {
                staged = try await stageItem(provider: result.itemProvider, stagingRoot: stagingRoot)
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
            // Read the real capture time from EXIF / movie metadata (no library permission
            // needed). Provider temp files and Live Photo resources carry no usable date.
            let capturedAt = await MediaCaptureDateReader.captureDate(for: stagedCopy.fileURL, kind: kind)
            report(progress, base + step * 0.4, "正在加密保存第 \(index + 1)/\(total) 个项目…")
            do {
                let item = try await importViaRepository(
                    repository: repository,
                    sourceURL: stagedCopy.fileURL,
                    liveVideoURL: stagedCopy.liveVideoURL,
                    originalName: stagedCopy.displayName,
                    mediaKind: kind,
                    lensTag: nil,
                    recordedAt: capturedAt ?? stagedCopy.creationDate ?? Date(),
                    expectedProfile: profile
                )
                importedItems.append(item)
                let liveClipLost = stagedCopy.wasLivePhoto && item.liveVideoFileName == nil
                if liveClipLost {
                    partialLiveFailureCount += 1
                } else if let identifier = result.assetIdentifier, !identifier.isEmpty {
                    // Only fully imported items may be offered for deletion, so a Live
                    // Photo whose motion failed to encrypt never loses its original.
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
            assetIdentifiers: assetIdentifiers,
            partialLiveFailureCount: partialLiveFailureCount
        )
    }

    // MARK: - Staging

    private static func stageItem(provider: NSItemProvider, stagingRoot: URL) async throws -> StagedCopy? {
        let fm = FileManager.default
        try SecureFileStore.createDirectory(at: stagingRoot)
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try SecureFileStore.createDirectory(at: directory)

        do {
            // System Live Photos: load the paired object (no library permission) and
            // write both its still image and paired movie resource into staging.
            let isLivePhotoProvider = provider.canLoadObject(ofClass: PHLivePhoto.self)
            if isLivePhotoProvider {
                if let liveCopy = try? await stageLivePhoto(provider: provider, directory: directory) {
                    if Task.isCancelled {
                        try? fm.removeItem(at: liveCopy.directory)
                        return nil
                    }
                    return liveCopy
                }
                // The provider advertised a Live Photo but the paired resources could not
                // be extracted. Remove partial files and fall back to the still image rather
                // than the paired movie so the photo is not lost.
                try? fm.removeItem(at: directory)
                try SecureFileStore.createDirectory(at: directory)
            }

            guard let typeIdentifier = preferredTypeIdentifier(for: provider, imageFirst: isLivePhotoProvider) else {
                try? fm.removeItem(at: directory)
                return nil
            }
            // Resolve the extension from the type identifier actually loaded. The first
            // registered identifier may belong to another representation (for example an
            // image UTI when the movie representation was chosen).
            let providerExtension = UTType(typeIdentifier)?.preferredFilenameExtension ?? "bin"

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
                        let copied = try copyIntoStaging(
                            source: url,
                            providerExtension: providerExtension,
                            directory: directory,
                            wasLivePhoto: isLivePhotoProvider
                        )
                        continuation.resume(returning: copied)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
            if Task.isCancelled {
                try? fm.removeItem(at: directory)
                return nil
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

    private static func stageLivePhoto(provider: NSItemProvider, directory: URL) async throws -> StagedCopy? {
        let loaded: PHLivePhoto? = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<PHLivePhoto?, Error>) in
            provider.loadObject(ofClass: PHLivePhoto.self) { object, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: object as? PHLivePhoto)
                }
            }
        }
        guard let livePhoto = loaded else { return nil }

        let resources = PHAssetResource.assetResources(for: livePhoto)
        guard let photoResource = resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first(where: { $0.type == .photo }),
              let videoResource = resources.first(where: { $0.type == .fullSizePairedVideo })
                ?? resources.first(where: { $0.type == .pairedVideo }) else {
            return nil
        }

        let rawName = photoResource.originalFilename
        var safeName = FileNames.sanitizedFileName(rawName.isEmpty ? "LivePhoto" : rawName, fallback: "LivePhoto")
        if (safeName as NSString).pathExtension.isEmpty {
            let ext = UTType(photoResource.uniformTypeIdentifier)?.preferredFilenameExtension ?? "heic"
            safeName = "\(safeName).\(ext)"
        }
        let stem = (safeName as NSString).deletingPathExtension
        let photoURL = directory.appendingPathComponent(safeName)
        let videoURL = directory.appendingPathComponent("\(stem)_Live.mov")

        try await writeAssetResource(photoResource, to: photoURL)
        try await writeAssetResource(videoResource, to: videoURL)
        try validateStagedFile(at: photoURL)
        try validateStagedFile(at: videoURL)

        return StagedCopy(
            fileURL: photoURL,
            liveVideoURL: videoURL,
            wasLivePhoto: true,
            displayName: safeName,
            creationDate: nil,
            directory: directory
        )
    }

    private static func writeAssetResource(_ resource: PHAssetResource, to url: URL) async throws {
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: resource, toFile: url, options: options) { error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    private static func validateStagedFile(at url: URL) throws {
        let fm = FileManager.default
        let attributes = try? fm.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw ImportError.emptyFile
        }
        try SecureFileStore.setCompleteProtection(at: url)
    }

    private static func copyIntoStaging(
        source: URL,
        providerExtension: String,
        directory: URL,
        wasLivePhoto: Bool
    ) throws -> StagedCopy {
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
            liveVideoURL: nil,
            wasLivePhoto: wasLivePhoto,
            displayName: safeName,
            creationDate: creationDate,
            directory: directory
        )
    }

    private static func preferredTypeIdentifier(for provider: NSItemProvider, imageFirst: Bool = false) -> String? {
        let identifiers = provider.registeredTypeIdentifiers
        let movie = identifiers.first(where: { UTType($0)?.conforms(to: .movie) == true })
        let image = identifiers.first(where: { UTType($0)?.conforms(to: .image) == true })
        // A Live Photo provider also exposes its paired movie; when the paired resources
        // cannot be extracted, prefer the still image over importing the movie alone.
        if imageFirst, let image = image {
            return image
        }
        if let movie = movie {
            return movie
        }
        if let image = image {
            return image
        }
        return identifiers.first
    }

    // MARK: - Repository bridge & progress

    private static func importViaRepository(
        repository: VaultRepository,
        sourceURL: URL,
        liveVideoURL: URL?,
        originalName: String,
        mediaKind: VaultMediaKind,
        lensTag: String?,
        recordedAt: Date,
        expectedProfile: VaultProfile
    ) async throws -> VaultItem {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<VaultItem, Error>) in
            repository.importFileAsync(
                sourceURL: sourceURL,
                originalName: originalName,
                mediaKind: mediaKind,
                source: .photoLibrary,
                folderID: nil,
                lensTag: lensTag,
                recordedAt: recordedAt,
                liveVideoURL: liveVideoURL,
                expectedProfile: expectedProfile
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
