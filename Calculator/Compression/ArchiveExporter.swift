import Foundation

typealias ExportItemDecryptor = (VaultItem, String?, URL) throws -> Void

enum ArchiveExportError: LocalizedError {
    case emptyPlan
    case cancelled
    case busy
    case packagingFailed(String)
    case filesystem(String)

    var isCancellation: Bool {
        if case .cancelled = self { return true }
        return false
    }

    var errorDescription: String? {
        switch self {
        case .emptyPlan:
            return "所选内容为空，无法导出。"
        case .cancelled:
            return "导出已取消。"
        case .busy:
            return "已有导出任务正在进行，请稍候。"
        case .packagingFailed(let detail):
            return "打包失败：\(detail)"
        case .filesystem(let detail):
            return detail
        }
    }
}

/// Throttles high-frequency progress callbacks from the archiving libraries.
private final class ArchiveProgressRelay {
    private let lock = NSLock()
    private var lastFraction = -1.0
    private let base: Double
    private let span: Double
    private let report: (Double) -> Void

    init(base: Double, span: Double, report: @escaping (Double) -> Void) {
        self.base = base
        self.span = span
        self.report = report
    }

    func update(_ raw: Double) {
        let clamped = min(max(raw, 0.0), 1.0)
        lock.lock()
        let shouldReport = clamped >= 1.0 || lastFraction < 0 || (clamped - lastFraction) >= 0.01
        if shouldReport {
            lastFraction = clamped
        }
        lock.unlock()
        if shouldReport {
            report(base + span * clamped)
        }
    }
}

/// Runs exports on its own serial queue:
/// 1. creates a protected session directory under `.VaultData/tmp/export/<UUID>/`,
/// 2. decrypts selected vault items into a protected `staging/` tree,
/// 3. creates the encrypted `.zip` / `.7z` archive (or a plain `.zip` when `password` is nil),
/// 4. deletes plaintext staging immediately,
/// 5. hands the archive URL + owning session directory to the caller for sharing.
/// `cleanup(share:)` (or `cancelAndCleanup()` on lock) erases the whole session directory.
final class ArchiveExporter {
    private let baseTemp: URL
    private let baseTemps: [URL]
    private let workerQueue = DispatchQueue(label: "com.discreetvault.export", qos: .userInitiated)
    private let stateLock = NSLock()

    private var isExporting = false
    private var cancelRequested = false
    private var purgeAllAfterExport = false
    private var activeSessionID = UUID()
    private var activeSessionDirectory: URL?
    private var abortCurrent: (() -> Void)?

    init(exportTempDirectory: URL, secondaryExportTempDirectory: URL? = nil) {
        self.baseTemp = exportTempDirectory
        var temps = [exportTempDirectory]
        if let secondary = secondaryExportTempDirectory,
           secondary.standardizedFileURL != exportTempDirectory.standardizedFileURL {
            temps.append(secondary)
        }
        self.baseTemps = temps
    }

    /// Thread-safe to call from any queue. `progress` and `completion` are delivered on main.
    func export(
        plan: ExportPlan,
        format: ArchiveFormat,
        password: String?,
        exportTempDirectory: URL? = nil,
        stripPhotoMetadata: Bool = false,
        decryptItem: @escaping ExportItemDecryptor,
        progress: @escaping (Double, String) -> Void,
        completion: @escaping (Result<ExportShareRequest, Error>) -> Void
    ) {
        if let password = password {
            guard PasswordPolicy.isValidExportPassword(password) else {
                DispatchQueue.main.async {
                    completion(.failure(ArchiveExportError.packagingFailed("导出密码无效。")))
                }
                return
            }
        } else if format != .zip {
            DispatchQueue.main.async {
                completion(.failure(ArchiveExportError.packagingFailed("普通导出仅支持 ZIP 格式。")))
            }
            return
        }
        guard !plan.isEmpty else {
            DispatchQueue.main.async {
                completion(.failure(ArchiveExportError.emptyPlan))
            }
            return
        }
        let base = exportTempDirectory ?? baseTemp
        guard baseTemps.contains(where: { $0.standardizedFileURL == base.standardizedFileURL }) else {
            DispatchQueue.main.async {
                completion(.failure(ArchiveExportError.filesystem("导出临时目录无效。")))
            }
            return
        }
        do {
            try SecureFileStore.createDirectory(at: base)
        } catch {
            DispatchQueue.main.async {
                completion(.failure(ArchiveExportError.filesystem("无法准备导出临时目录：\(error.localizedDescription)")))
            }
            return
        }

        let sessionID = UUID()
        let sessionDir = base.appendingPathComponent(sessionID.uuidString, isDirectory: true)
        stateLock.lock()
        if isExporting {
            stateLock.unlock()
            DispatchQueue.main.async {
                completion(.failure(ArchiveExportError.busy))
            }
            return
        }
        isExporting = true
        cancelRequested = false
        activeSessionID = sessionID
        activeSessionDirectory = sessionDir
        abortCurrent = nil
        stateLock.unlock()

        let stagingDir = sessionDir.appendingPathComponent("staging", isDirectory: true)
        let archiveURL = sessionDir.appendingPathComponent("Archive_\(ExportPlanner.archiveTimestamp()).\(format.fileExtension)")

        workerQueue.async { [weak self] in
            guard let self = self else { return }
            let fm = FileManager.default
            let result: Result<ExportShareRequest, Error>

            do {
                try SecureFileStore.createDirectory(at: sessionDir)
                try SecureFileStore.createDirectory(at: stagingDir)

                for relativeDirectory in plan.emptyDirectories {
                    guard let directoryURL = Self.stagingURL(for: relativeDirectory, under: stagingDir) else {
                        throw ArchiveExportError.filesystem("导出目录路径无效。")
                    }
                    try SecureFileStore.createDirectory(at: directoryURL)
                }

                let totalFiles = plan.files.count
                for (index, entry) in plan.files.enumerated() {
                    if self.isCancelled(sessionID: sessionID) {
                        throw ArchiveExportError.cancelled
                    }
                    guard let fileURL = Self.stagingURL(for: entry.archivePath, under: stagingDir) else {
                        throw ArchiveExportError.filesystem("导出文件路径无效。")
                    }
                    try SecureFileStore.createDirectory(at: fileURL.deletingLastPathComponent())
                    do {
                        try decryptItem(entry.item, entry.encryptedFileNameOverride, fileURL)
                    } catch {
                        if self.isCancelled(sessionID: sessionID) {
                            throw ArchiveExportError.cancelled
                        }
                        let failedName = (entry.archivePath as NSString).lastPathComponent
                        throw ArchiveExportError.filesystem("解密“\(failedName)”失败：\(error.localizedDescription)")
                    }
                    if stripPhotoMetadata {
                        let failedName = (entry.archivePath as NSString).lastPathComponent
                        if entry.encryptedFileNameOverride != nil || entry.item.mediaKind == .video {
                            // Live Photo companion clips and ordinary videos are re-muxed
                            // without location/device metadata so the photo's clean EXIF
                            // cannot be undone by the paired .mov/.mp4 next to it.
                            let sanitized = VideoMetadataSanitizer.sanitizeInPlaceIfSupported(
                                at: fileURL,
                                shouldCancel: { self.isCancelled(sessionID: sessionID) }
                            )
                            guard sanitized else {
                                if self.isCancelled(sessionID: sessionID) {
                                    throw ArchiveExportError.cancelled
                                }
                                throw ArchiveExportError.filesystem("清除“\(failedName)”的视频元数据失败，已取消导出。")
                            }
                        } else if entry.item.mediaKind == .photo {
                            guard ExifSanitizer.sanitizeInPlaceIfSupported(at: fileURL) else {
                                throw ArchiveExportError.filesystem("清除“\(failedName)”的照片元数据失败，已取消导出。")
                            }
                        }
                    }
                    if stripPhotoMetadata {
                        // Do not leave the staging file's creation/modification time in ZIP
                        // headers; 7z already omits timestamps. 1980-01-02 00:00:00 UTC stays
                        // above the ZIP DOS timestamp floor even in western time zones.
                        let neutralDate = Date(timeIntervalSince1970: 315_619_200)
                        try? fm.setAttributes(
                            [.modificationDate: neutralDate, .creationDate: neutralDate],
                            ofItemAtPath: fileURL.path
                        )
                    }
                    let fraction = totalFiles > 0
                        ? 0.03 + 0.32 * Double(index + 1) / Double(totalFiles)
                        : 0.35
                    self.report(progress, fraction: fraction, message: "正在解密文件 \(index + 1)/\(totalFiles)…")
                }

                if self.isCancelled(sessionID: sessionID) {
                    throw ArchiveExportError.cancelled
                }
                let isEncrypted = password != nil
                self.report(
                    progress,
                    fraction: 0.36,
                    message: isEncrypted
                        ? (format == .zip ? "正在创建 AES-256 加密 ZIP…" : "正在创建 LZMA2 加密 7z…")
                        : "正在创建普通 ZIP…"
                )
                let relay = ArchiveProgressRelay(base: 0.36, span: 0.61) { value in
                    let message: String
                    if isEncrypted {
                        message = format == .zip ? "正在写入加密 ZIP…" : "正在压缩并加密 7z…"
                    } else {
                        message = "正在写入 ZIP…"
                    }
                    self.report(progress, fraction: value, message: message)
                }

                switch format {
                case .zip:
                    try ZipArchiveWriter.write(
                        stagingDirectory: stagingDir,
                        archiveURL: archiveURL,
                        password: password,
                        shouldCancel: { self.isCancelled(sessionID: sessionID) },
                        progress: { relay.update($0) }
                    )
                case .sevenZip:
                    guard let password = password else {
                        throw ArchiveExportError.packagingFailed("7z 导出必须设置密码。")
                    }
                    let control = SevenZipWriteControl()
                    self.setAbortHandler(sessionID: sessionID) { control.abort() }
                    try SevenZipArchiveWriter.write(
                        stagingDirectory: stagingDir,
                        archiveURL: archiveURL,
                        password: password,
                        control: control,
                        progress: { relay.update($0) }
                    )
                }

                if self.isCancelled(sessionID: sessionID) {
                    throw ArchiveExportError.cancelled
                }
                guard fm.fileExists(atPath: archiveURL.path) else {
                    throw ArchiveExportError.packagingFailed("压缩包创建失败。")
                }
                try? fm.removeItem(at: stagingDir)
                try SecureFileStore.setCompleteProtection(at: archiveURL)

                let purgeAll = self.clearActive(sessionID: sessionID)
                if purgeAll {
                    try? fm.removeItem(at: sessionDir)
                    for tempBase in self.baseTemps {
                        SecureFileStore.removeContents(of: tempBase)
                    }
                    result = .failure(ArchiveExportError.cancelled)
                } else {
                    self.report(progress, fraction: 1.0, message: password == nil ? "打包完成" : "加密打包完成")
                    let request = ExportShareRequest(url: archiveURL, sessionDirectory: sessionDir, format: format)
                    result = .success(request)
                }
            } catch {
                try? fm.removeItem(at: stagingDir)
                let zipCancelled = (error as? ZipArchiveWriteError) == .cancelled
                let wasCancelled = self.isCancelled(sessionID: sessionID)
                    || (error as? ArchiveExportError)?.isCancellation == true
                    || zipCancelled
                let purgeAll = self.clearActive(sessionID: sessionID)
                try? fm.removeItem(at: sessionDir)
                if purgeAll {
                    for tempBase in self.baseTemps {
                        SecureFileStore.removeContents(of: tempBase)
                    }
                }
                if wasCancelled {
                    result = .failure(ArchiveExportError.cancelled)
                } else if let exportError = error as? ArchiveExportError {
                    result = .failure(exportError)
                } else {
                    result = .failure(ArchiveExportError.packagingFailed(error.localizedDescription))
                }
            }

            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    /// Thread-safe read of whether an export worker is still running or unwinding.
    var hasActiveExport: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return isExporting
    }

    /// Aborts an in-flight export (7z is aborted immediately; ZIP stops at the next check)
    /// and erases any idle temporary export data. Plaintext staging is always protected by
    /// `.complete` file protection and is removed as soon as the worker unwinds. Sessions in
    /// `excludedDirectories` are kept for their pending deferred share cleanup.
    func cancelAndCleanup(excluding excludedDirectories: Set<URL> = []) {
        stateLock.lock()
        cancelRequested = true
        let abort = abortCurrent
        let exporting = isExporting
        let sessionDir = activeSessionDirectory
        if !exporting {
            activeSessionDirectory = nil
            abortCurrent = nil
            cancelRequested = false
            purgeAllAfterExport = false
            activeSessionID = UUID()
        } else if excludedDirectories.isEmpty {
            // Device lock / full cleanup requested while an export is still unwinding:
            // purge every idle session as soon as the worker finishes.
            purgeAllAfterExport = true
        }
        stateLock.unlock()

        abort?()
        if !exporting {
            let bases = baseTemps
            let excludedPaths = Set(excludedDirectories.map { $0.standardizedFileURL.path })
            workerQueue.async {
                let fm = FileManager.default
                for base in bases {
                    if let sessionDir = sessionDir,
                       VaultPaths.isInside(sessionDir, directory: base),
                       !excludedPaths.contains(sessionDir.standardizedFileURL.path) {
                        try? fm.removeItem(at: sessionDir)
                    }
                    if excludedPaths.isEmpty {
                        SecureFileStore.removeContents(of: base)
                    } else {
                        guard let children = try? fm.contentsOfDirectory(
                            at: base,
                            includingPropertiesForKeys: nil,
                            options: []
                        ) else { continue }
                        for child in children where !excludedPaths.contains(child.standardizedFileURL.path) {
                            try? fm.removeItem(at: child)
                        }
                    }
                }
            }
        }
    }

    /// Deletes an export session (archive + staging) after the share sheet is dismissed.
    /// `completion` runs on the main queue after the session directory is actually gone.
    func cleanup(share: ExportShareRequest, completion: (() -> Void)? = nil) {
        let sessionDir = share.sessionDirectory
        guard baseTemps.contains(where: { VaultPaths.isInside(sessionDir, directory: $0) }) else {
            if let completion = completion {
                DispatchQueue.main.async(execute: completion)
            }
            return
        }
        workerQueue.async {
            try? FileManager.default.removeItem(at: sessionDir)
            if let completion = completion {
                DispatchQueue.main.async(execute: completion)
            }
        }
    }

    /// Synchronous variant for a background-task expiration handler, where the app may be
    /// suspended as soon as the handler returns. The session belongs to a finished export,
    /// so deleting it directly avoids blocking on the export queue if a new export started.
    func cleanupSynchronously(share: ExportShareRequest) {
        let sessionDir = share.sessionDirectory
        guard baseTemps.contains(where: { VaultPaths.isInside(sessionDir, directory: $0) }) else { return }
        try? FileManager.default.removeItem(at: sessionDir)
    }

    /// Best-effort cleanup of leftover idle sessions (called on lock/unlock). Sessions in
    /// `excludedDirectories` are kept for their pending deferred share cleanup.
    func cleanupIdleTempDirectories(excluding excludedDirectories: Set<URL> = []) {
        stateLock.lock()
        let exporting = isExporting
        stateLock.unlock()
        guard !exporting else { return }
        let bases = baseTemps
        let excludedPaths = Set(excludedDirectories.map { $0.standardizedFileURL.path })
        workerQueue.async {
            let fm = FileManager.default
            for base in bases {
                guard let children = try? fm.contentsOfDirectory(
                    at: base,
                    includingPropertiesForKeys: nil,
                    options: []
                ) else { continue }
                for child in children where !excludedPaths.contains(child.standardizedFileURL.path) {
                    try? fm.removeItem(at: child)
                }
            }
        }
    }

    // MARK: - Private

    private func isCancelled(sessionID: UUID) -> Bool {
        stateLock.lock()
        let value = isExporting && activeSessionID == sessionID && cancelRequested
        stateLock.unlock()
        return value
    }

    private func setAbortHandler(sessionID: UUID, handler: @escaping () -> Void) {
        stateLock.lock()
        var shouldAbortImmediately = false
        if activeSessionID == sessionID {
            abortCurrent = handler
            shouldAbortImmediately = cancelRequested
        }
        stateLock.unlock()
        if shouldAbortImmediately {
            handler()
        }
    }

    private func clearActive(sessionID: UUID) -> Bool {
        stateLock.lock()
        var purgeAll = false
        if activeSessionID == sessionID {
            isExporting = false
            activeSessionDirectory = nil
            abortCurrent = nil
            cancelRequested = false
            purgeAll = purgeAllAfterExport
            purgeAllAfterExport = false
            activeSessionID = UUID()
        }
        stateLock.unlock()
        return purgeAll
    }

    private func report(_ progress: @escaping (Double, String) -> Void, fraction: Double, message: String) {
        let clamped = min(max(fraction, 0.0), 1.0)
        DispatchQueue.main.async {
            progress(clamped, message)
        }
    }

    private static func stagingURL(for relativePath: String, under stagingDirectory: URL) -> URL? {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return nil }
        let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else { return nil }
        var url = stagingDirectory
        for component in components {
            if component.isEmpty || component == "." || component == ".." {
                return nil
            }
            url.appendPathComponent(component, isDirectory: false)
        }
        let rootPrefix = stagingDirectory.standardizedFileURL.path + "/"
        guard url.standardizedFileURL.path.hasPrefix(rootPrefix) else { return nil }
        return url
    }
}
