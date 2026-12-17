import Foundation

/// Imports arbitrary files chosen with the system document picker.
/// Security-scoped access is always balanced, staging copies are protected and removed,
/// and the original URL list is returned so the caller can offer deletion afterwards.
enum DocumentImportService {
    struct PreparedImport {
        let displayName: String
        let stagedURL: URL
        let kind: VaultMediaKind
        let originalURL: URL
    }

    static func prepare(url: URL, stagingRoot: URL) throws -> PreparedImport {
        let fm = FileManager.default
        let accessed = url.startAccessingSecurityScopedResource()
        let directory = stagingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var succeeded = false
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
            if !succeeded {
                try? fm.removeItem(at: directory)
            }
        }

        try SecureFileStore.createDirectory(at: stagingRoot)
        try SecureFileStore.createDirectory(at: directory)
        let displayName = FileNames.sanitizedFileName(url.lastPathComponent, fallback: "导入文件")
        let stagedURL = directory.appendingPathComponent(displayName)

        do {
            try SecureFileStore.copyProtected(from: url, to: stagedURL)
        } catch {
            // iCloud / provider URLs can require coordinated reading.
            try coordinatedCopy(from: url, to: stagedURL)
        }
        let attributes = try? fm.attributesOfItem(atPath: stagedURL.path)
        let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        guard size > 0 else {
            throw VaultRepositoryError.storageFailure("“\(displayName)”为空文件，无法导入。")
        }
        succeeded = true
        return PreparedImport(
            displayName: displayName,
            stagedURL: stagedURL,
            kind: FileClassifier.classify(url: url),
            originalURL: url
        )
    }

    static func cleanupStaging(for prepared: PreparedImport) {
        try? FileManager.default.removeItem(at: prepared.stagedURL.deletingLastPathComponent())
    }

    private static func coordinatedCopy(from source: URL, to destination: URL) throws {
        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copyError: Error?
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readURL in
            do {
                try SecureFileStore.copyProtected(from: readURL, to: destination)
            } catch {
                copyError = error
            }
        }
        if let coordinationError = coordinationError {
            throw coordinationError
        }
        if let copyError = copyError {
            throw copyError
        }
    }
}
