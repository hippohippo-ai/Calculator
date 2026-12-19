import Foundation
import UIKit
import AVFoundation
import ImageIO
import CryptoKit

enum VaultRepositoryError: LocalizedError, Equatable {
    case locked
    case duplicateFolderName
    case defaultFolderProtected
    case folderNotFound
    case itemNotFound
    case invalidMove
    case invalidName(String)
    case storageFailure(String)

    var errorDescription: String? {
        switch self {
        case .locked:
            return "图库已锁定，请重新解锁。"
        case .duplicateFolderName:
            return "当前分类中已存在同名文件夹。"
        case .defaultFolderProtected:
            return "默认文件夹不能重命名或删除。"
        case .folderNotFound:
            return "目标文件夹不存在或已被删除。"
        case .itemNotFound:
            return "文件不存在或已被删除。"
        case .invalidMove:
            return "不能将文件移动到其他分类的文件夹。"
        case .invalidName(let detail):
            return detail
        case .storageFailure(let detail):
            return detail
        }
    }
}

/// Encrypted vault storage engine.
///
/// - Every file, thumbnail and the JSON index is encrypted with AES-GCM using the random
///   master key that `PasswordService` unwraps from the Keychain envelope.
/// - All persistent data is stored under `Library/Application Support/.VaultData/`.
/// - A single serial worker queue protects the index, key and file operations.
/// - Camera/import pipeline only writes *encrypted* blobs into `.VaultData`.
final class VaultRepository: ObservableObject {
    static let defaultFolderName = "默认文件夹"

    /// Deleted items stay recoverable in Recently Deleted for this many days.
    static let trashRetentionDays = 30
    static let trashRetentionInterval: TimeInterval = TimeInterval(trashRetentionDays) * 24 * 60 * 60

    static let indexAAD = Data("Calculator.Vault.Index.v1".utf8)
    static let thumbnailAAD = Data("Calculator.Vault.Thumbnail.v1".utf8)

    @Published private(set) var items: [VaultItem] = []
    @Published private(set) var trashedItems: [VaultItem] = []
    @Published private(set) var folders: [VaultFolder] = []
    @Published private(set) var isUnlocked = false

    private let sessionLock = NSLock()
    private var _paths: VaultPaths
    private var _masterKey: SymmetricKey?
    private var _sessionID = UUID()

    var paths: VaultPaths {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _paths
    }

    private var masterKey: SymmetricKey? {
        get {
            sessionLock.lock()
            defer { sessionLock.unlock() }
            return _masterKey
        }
        set {
            sessionLock.lock()
            _masterKey = newValue
            sessionLock.unlock()
        }
    }

    private let workerQueue = DispatchQueue(label: "com.discreetvault.vault.repository", qos: .userInitiated)
    private let workerKey = DispatchSpecificKey<UInt8>()
    private var index: VaultIndex?
    private let thumbnailCache = NSCache<NSString, UIImage>()

    init(paths: VaultPaths) {
        self._paths = paths
        workerQueue.setSpecific(key: workerKey, value: 1)
        thumbnailCache.countLimit = 160
        thumbnailCache.totalCostLimit = 48 * 1024 * 1024
    }

    // MARK: - Session lifecycle

    private struct SessionSnapshot {
        let paths: VaultPaths
        let masterKey: SymmetricKey?
        let sessionID: UUID
    }

    private func sessionSnapshot() -> SessionSnapshot {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return SessionSnapshot(paths: _paths, masterKey: _masterKey, sessionID: _sessionID)
    }

    private func currentSessionID() -> UUID {
        sessionLock.lock()
        defer { sessionLock.unlock() }
        return _sessionID
    }

    private func restoreSession(_ snapshot: SessionSnapshot) {
        sessionLock.lock()
        _paths = snapshot.paths
        _masterKey = snapshot.masterKey
        _sessionID = snapshot.sessionID
        sessionLock.unlock()
    }

    private func updateSession(paths: VaultPaths, sessionID: UUID) {
        sessionLock.lock()
        _paths = paths
        _masterKey = nil
        _sessionID = sessionID
        sessionLock.unlock()
    }

    private func updatePathsOnly(_ newPaths: VaultPaths) {
        sessionLock.lock()
        _paths = newPaths
        sessionLock.unlock()
    }

    /// Main-thread friendly. Loads and validates the encrypted index, repairs missing
    /// default folders, and publishes `folders`/`items` synchronously when called on main.
    /// Passing a different profile switches the repository to that vault's directory tree.
    func unlock(with masterKey: SymmetricKey, profile: VaultProfile = .primary) throws {
        let snapshot: VaultIndex = try syncOnWorker {
            let previous = self.sessionSnapshot()
            if previous.paths.profile != profile {
                self.thumbnailCache.removeAllObjects()
            }
            let newSessionID = UUID()
            self.updateSession(paths: VaultPaths(profile: profile), sessionID: newSessionID)
            do {
                return try self.unlockLocked(with: masterKey)
            } catch {
                self.index = nil
                self.thumbnailCache.removeAllObjects()
                self.restoreSession(previous)
                throw error
            }
        }
        let apply: () -> Void = { [weak self] in
            guard let self = self else { return }
            let split = Self.splitItems(snapshot.items)
            self.folders = snapshot.folders
            self.items = split.active
            self.trashedItems = split.trashed
            self.isUnlocked = true
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async { apply() }
        }
    }

    /// Drops the master key, session token, index and decrypted thumbnail cache without
    /// ever blocking the caller on the worker queue. In-flight imports/encryptions observe
    /// the changed session token at their next chunk or poll and abort; the index and the
    /// primary profile path are released asynchronously once the worker is free.
    func lock() {
        let newSessionID = UUID()
        sessionLock.lock()
        _masterKey = nil
        _sessionID = newSessionID
        sessionLock.unlock()
        thumbnailCache.removeAllObjects()

        let clearPublished: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isUnlocked = false
            self.folders = []
            self.items = []
            self.trashedItems = []
        }
        if Thread.isMainThread {
            clearPublished()
        } else {
            DispatchQueue.main.async { clearPublished() }
        }

        // Never block the main thread behind an in-flight import/encryption or thumbnail
        // wait. The key and session token are already gone, so the worker's long operations
        // stop at the next chunk or poll and saveIndexLocked fails with .locked. The index
        // and the default profile path are released on the worker queue once it is free.
        workerQueue.async { [weak self] in
            guard let self = self, self.currentSessionID() == newSessionID else { return }
            self.index = nil
            self.updatePathsOnly(VaultPaths(profile: .primary))
        }
    }

    /// Thread-safe snapshot of the active vault paths. Never blocks on the worker queue.
    func currentPaths() -> VaultPaths {
        paths
    }

    func defaultFolder(for category: VaultCategory) -> VaultFolder? {
        folders.first(where: { $0.isDefault && $0.category == category })
    }

    func itemCount(inFolder folderID: UUID) -> Int {
        items.reduce(0) { $0 + ($1.folderID == folderID ? 1 : 0) }
    }

    /// Expiration date of a trashed item, or nil for an active item.
    static func trashExpirationDate(for item: VaultItem) -> Date? {
        item.deletedAt.map { $0.addingTimeInterval(trashRetentionInterval) }
    }

    private static func isTrashExpired(_ item: VaultItem, now: Date) -> Bool {
        guard let deletedAt = item.deletedAt else { return false }
        return now.timeIntervalSince(deletedAt) >= trashRetentionInterval
    }

    /// Splits the index into active items (original order) and trashed items (newest
    /// deletion first). Active items are the only ones published through `items`.
    private static func splitItems(_ all: [VaultItem]) -> (active: [VaultItem], trashed: [VaultItem]) {
        var active: [VaultItem] = []
        var trashed: [VaultItem] = []
        active.reserveCapacity(all.count)
        for item in all {
            if item.isTrashed {
                trashed.append(item)
            } else {
                active.append(item)
            }
        }
        trashed.sort { lhs, rhs in
            let lhsDate = lhs.deletedAt ?? .distantPast
            let rhsDate = rhs.deletedAt ?? .distantPast
            if lhsDate != rhsDate { return lhsDate > rhsDate }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
        return (active, trashed)
    }

    // MARK: - Pending camera recovery

    /// Imports raw camera files left in `.work/camera` by an interrupted background
    /// transition or a locked-device import failure. Successful files are removed;
    /// files that still cannot be read stay for the next unlock.
    ///
    /// A Live companion clip is never imported as a standalone video item. It is paired
    /// with its photo when both survived, or attached to the photo item that owns it.
    /// The clip always follows the photo's lifecycle (delete, restore, permanent delete,
    /// export).
    func recoverPendingWorkingFiles() {
        workerQueue.async { [weak self] in
            guard let self = self, self.masterKey != nil,
                  let rawURLs = self.cameraWorkFiles() else { return }

            // Captures made while the vault was locked are sealed as <original>.bvlt.
            // Unseal them into a private staging directory so the existing import and
            // Live-clip pairing pipeline can process them. The sealed originals are only
            // removed after their staged copy imported (or attached) successfully.
            var workingURLs: [URL] = []
            var sealedSources: [URL: URL] = [:]
            var recoveryStageDir: URL?
            let fm = FileManager.default
            let rawNames = Set(rawURLs.map { $0.lastPathComponent })
            let opSessionID = self.currentSessionID()
            let isCancelled: () -> Bool = { [weak self] in
                guard let self = self else { return true }
                return self.currentSessionID() != opSessionID
            }
            for url in rawURLs {
                let rawName = url.lastPathComponent
                if rawName.hasPrefix("."), rawName.hasSuffix(".vlt.tmp") {
                    // Leftover encrypted temporary file from an interrupted blind seal.
                    try? fm.removeItem(at: url)
                    continue
                }
                guard url.pathExtension.lowercased() == BlindCaptureCrypto.sealedExtension else {
                    workingURLs.append(url)
                    continue
                }
                let originalName = String(rawName.dropLast(BlindCaptureCrypto.sealedExtension.count + 1))
                guard !originalName.isEmpty, let key = self.masterKey else { continue }
                if rawNames.contains(originalName) {
                    // The plaintext original and its sealed copy both survived a crash
                    // between sealing and deleting the plaintext. Import the plaintext and
                    // drop the duplicate sealed copy instead of importing the media twice.
                    try? fm.removeItem(at: url)
                    continue
                }
                if isCancelled() { continue }
                let dir: URL
                if let existing = recoveryStageDir {
                    dir = existing
                } else {
                    let created = self.paths.stagingDirectory
                        .appendingPathComponent("camera-recovery-\(UUID().uuidString)", isDirectory: true)
                    do {
                        try SecureFileStore.createDirectory(at: created)
                    } catch {
                        continue
                    }
                    recoveryStageDir = created
                    dir = created
                }
                let stagedURL = dir.appendingPathComponent(originalName)
                do {
                    try BlindCaptureCrypto.unsealFile(
                        at: url,
                        to: stagedURL,
                        masterKey: key,
                        shouldCancel: isCancelled
                    )
                    sealedSources[stagedURL] = url
                    workingURLs.append(stagedURL)
                } catch {
                    try? fm.removeItem(at: stagedURL)
                }
            }
            defer {
                for (stagedURL, sealedURL) in sealedSources where !fm.fileExists(atPath: stagedURL.path) {
                    try? fm.removeItem(at: sealedURL)
                }
                if let recoveryStageDir = recoveryStageDir {
                    try? fm.removeItem(at: recoveryStageDir)
                }
            }

            var photoURLs: [URL] = []
            var liveClipURLs: [(url: URL, baseStem: String)] = []
            var videoURLs: [URL] = []
            for url in workingURLs {
                let ext = url.pathExtension.lowercased()
                if FileClassifier.photoExtensions.contains(ext) {
                    photoURLs.append(url)
                } else if let baseStem = Self.liveClipBaseStem(forFileName: url.lastPathComponent) {
                    liveClipURLs.append((url, baseStem))
                } else if FileClassifier.videoExtensions.contains(ext) {
                    videoURLs.append(url)
                }
            }

            // 1. Photos first, each paired with its Live companion clip when both survived.
            var pairedClipPaths = Set<String>()
            var pendingPhotoStems = Set<String>()
            for url in photoURLs {
                let liveVideoURL = Self.pairedLiveClipURL(forPhotoURL: url)
                if let item = self.importRecoveredFileLocked(url, mediaKind: .photo, liveVideoURL: liveVideoURL) {
                    if let liveVideoURL = liveVideoURL, item.liveVideoFileName != nil {
                        pairedClipPaths.insert(liveVideoURL.path)
                    }
                } else {
                    pendingPhotoStems.insert(url.deletingPathExtension().lastPathComponent.lowercased())
                }
            }

            // 2. Ordinary recordings (not Live companion clips) are imported as videos.
            for url in videoURLs {
                _ = self.importRecoveredFileLocked(url, mediaKind: .video, liveVideoURL: nil)
            }

            // 3. Leftover Live companion clips are never imported as standalone videos.
            // Attach them to the photo that owns them; keep the raw file while its photo
            // is still waiting in the camera work directory or no photo matches yet.
            for clip in liveClipURLs where !pairedClipPaths.contains(clip.url.path) {
                if pendingPhotoStems.contains(clip.baseStem.lowercased()) { continue }
                self.attachRecoveredLiveClipLocked(clipURL: clip.url, baseStem: clip.baseStem)
            }

            // 4. Attach standalone Live-clip video items left by older builds to their
            // photo, and move unmatched ones out of Videos into Recently Deleted.
            self.persistStandaloneLiveClipMigrationLocked(pendingPhotoStems: pendingPhotoStems)
        }
    }

    /// Live companion clip extensions in pairing-preference order: `.mov` for a real
    /// system Live Photo, `.mp4` for the legacy silent clip.
    private static let liveClipExtensions = ["mov", "mp4"]

    /// Returns the photo stem of a Live companion clip file name (`<stem>_Live.mov` or
    /// `<stem>_Live.mp4`), or nil when the name is not a Live companion clip.
    private static func liveClipBaseStem(forFileName fileName: String) -> String? {
        let nsName = fileName as NSString
        guard liveClipExtensions.contains(nsName.pathExtension.lowercased()) else { return nil }
        let stem = nsName.deletingPathExtension
        guard stem.lowercased().hasSuffix("_live") else { return nil }
        let base = String(stem.dropLast(5))
        return base.isEmpty ? nil : base
    }

    /// Raw Live companion clip saved next to a raw photo in `.work/camera`, if it survived.
    private static func pairedLiveClipURL(forPhotoURL url: URL) -> URL? {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let liveStem = url.deletingPathExtension().lastPathComponent + "_Live"
        return liveClipExtensions
            .map { directory.appendingPathComponent("\(liveStem).\($0)") }
            .first { fm.fileExists(atPath: $0.path) }
    }

    /// Regular files in `.work/camera`, sorted by name. Nil when the directory cannot be
    /// read, so callers keep pending raw files for the next unlock.
    private func cameraWorkFiles() -> [URL]? {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: paths.cameraWorkDirectory,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return nil }
        return urls
            .filter { url in
                var isDirectory: ObjCBool = false
                return fm.fileExists(atPath: url.path, isDirectory: &isDirectory) && !isDirectory.boolValue
            }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Imports one raw camera file from `.work/camera` and returns the new item, or nil
    /// when the import failed so the caller keeps the raw files for the next unlock. On
    /// success the raw file is removed; the paired Live clip is removed only when the
    /// import stored it.
    private func importRecoveredFileLocked(_ url: URL, mediaKind: VaultMediaKind, liveVideoURL: URL?) -> VaultItem? {
        let fm = FileManager.default
        let stem = url.deletingPathExtension().lastPathComponent
        let lens = CameraLens.allCases.first { stem.hasSuffix("_\($0.shortTag)") }
        let name = FileNames.sanitizedFileName(url.lastPathComponent, fallback: "恢复的拍摄文件")
        do {
            let item = try importCoreLocked(
                sourceURL: url,
                originalName: name,
                mediaKind: mediaKind,
                source: .camera,
                folderID: nil,
                lensTag: lens?.shortTag,
                recordedAt: MediaCaptureDateReader.fileDateFallback(url) ?? Date(),
                liveVideoURL: liveVideoURL
            )
            try? fm.removeItem(at: url)
            if let liveVideoURL = liveVideoURL, item.liveVideoFileName != nil {
                try? fm.removeItem(at: liveVideoURL)
            }
            return item
        } catch {
            // Data Protection may still block access. Retry on the next unlock.
            return nil
        }
    }

    /// Index of the photo item that owns a Live companion clip with the given photo stem.
    /// Prefers an active photo without a Live clip, then any active photo, then any photo.
    private func matchingPhotoPositionLocked(forBaseStem baseStem: String, in workingIndex: VaultIndex) -> Int? {
        let lowered = baseStem.lowercased()
        var activeWithClip: Int?
        var trashed: Int?
        for (position, item) in workingIndex.items.enumerated() {
            guard item.mediaKind == .photo,
                  (item.originalName as NSString).deletingPathExtension.lowercased() == lowered else { continue }
            if item.isTrashed {
                if trashed == nil { trashed = position }
            } else if item.liveVideoFileName == nil {
                return position
            } else if activeWithClip == nil {
                activeWithClip = position
            }
        }
        return activeWithClip ?? trashed
    }

    /// Attaches a leftover raw Live companion clip to the photo item that owns it and
    /// removes the raw file. Keeps the raw file when no photo matches or a transient
    /// failure occurs, so the clip is never imported as a standalone video or deleted.
    private func attachRecoveredLiveClipLocked(clipURL: URL, baseStem: String) {
        let opSessionID = currentSessionID()
        let isCancelled: () -> Bool = { [weak self] in
            guard let self = self else { return true }
            return self.currentSessionID() != opSessionID
        }
        guard !isCancelled(), let key = masterKey, var workingIndex = index else { return }
        let fm = FileManager.default
        guard let position = matchingPhotoPositionLocked(forBaseStem: baseStem, in: workingIndex) else {
            return
        }
        if workingIndex.items[position].liveVideoFileName != nil {
            // The photo already has its Live clip; the leftover file is a duplicate.
            try? fm.removeItem(at: clipURL)
            return
        }
        let candidateName = "\(UUID().uuidString).vlt"
        let candidateURL = paths.filesDirectory.appendingPathComponent(candidateName)
        do {
            try VaultCrypto.encryptFile(at: clipURL, to: candidateURL, using: key, shouldCancel: isCancelled)
            if isCancelled() {
                throw VaultCryptoError.cancelled
            }
        } catch {
            try? fm.removeItem(at: candidateURL)
            return
        }
        let previous = workingIndex.items[position]
        workingIndex.items[position].attachLiveClip(
            fileName: candidateName,
            fileExtension: clipURL.pathExtension.lowercased()
        )
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.items[position] = previous
            index = workingIndex
            try? fm.removeItem(at: candidateURL)
            return
        }
        publishLocked()
        try? fm.removeItem(at: clipURL)
    }

    private struct StandaloneLiveClipMigration {
        var changed = false
        var removedItemIDs: [UUID] = []
        var filesToDelete: [URL] = []
    }

    /// Older builds could import a Live companion clip as a standalone video item when its
    /// photo could not be imported. Such clips must never stay visible in Videos: attach
    /// them back to their photo when one exists, and otherwise move them to Recently
    /// Deleted so they follow the normal trash lifecycle. Returns the index changes and
    /// the files to delete after the updated index is saved.
    private func migrateStandaloneLiveClipsLocked(
        in workingIndex: inout VaultIndex,
        pendingPhotoStems: Set<String>
    ) -> StandaloneLiveClipMigration {
        var result = StandaloneLiveClipMigration()
        let now = Date()
        // Walk backwards so removing a clip item never shifts an index still to visit.
        for position in workingIndex.items.indices.reversed() {
            let video = workingIndex.items[position]
            guard video.mediaKind == .video,
                  video.source == .camera,
                  !video.isTrashed,
                  let baseStem = Self.liveClipBaseStem(forFileName: video.originalName) else { continue }
            if let photoPosition = matchingPhotoPositionLocked(forBaseStem: baseStem, in: workingIndex) {
                let attach = workingIndex.items[photoPosition].liveVideoFileName == nil
                if attach {
                    workingIndex.items[photoPosition].attachLiveClip(
                        fileName: video.encryptedFileName,
                        fileExtension: (video.originalName as NSString).pathExtension.lowercased()
                    )
                }
                workingIndex.items.remove(at: position)
                result.changed = true
                result.removedItemIDs.append(video.id)
                if let thumb = video.thumbnailFileName {
                    result.filesToDelete.append(paths.thumbnailsDirectory.appendingPathComponent(thumb))
                }
                if !attach {
                    result.filesToDelete.append(paths.filesDirectory.appendingPathComponent(video.encryptedFileName))
                }
            } else if !pendingPhotoStems.contains(baseStem.lowercased()) {
                // No photo owns this clip and none is waiting in `.work/camera`: hide it
                // from Videos by moving it to Recently Deleted.
                workingIndex.items[position].deletedAt = now
                result.changed = true
            }
        }
        return result
    }

    /// Saves a standalone Live-clip migration on the current index and publishes it.
    /// Rolls the index back and keeps the old files when saving fails.
    private func persistStandaloneLiveClipMigrationLocked(pendingPhotoStems: Set<String>) {
        guard let previousIndex = index else { return }
        var workingIndex = previousIndex
        let migration = migrateStandaloneLiveClipsLocked(
            in: &workingIndex,
            pendingPhotoStems: pendingPhotoStems
        )
        guard migration.changed else { return }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            return
        }
        applyLiveClipMigrationDeletions(migration)
        publishLocked()
    }

    private func applyLiveClipMigrationDeletions(_ migration: StandaloneLiveClipMigration) {
        let fm = FileManager.default
        for id in migration.removedItemIDs {
            thumbnailCache.removeObject(forKey: id.uuidString as NSString)
        }
        for url in migration.filesToDelete {
            try? fm.removeItem(at: url)
        }
    }

    /// Lowercased stems of raw photo files still waiting in `.work/camera`.
    private func pendingCameraPhotoStems() -> Set<String> {
        guard let urls = cameraWorkFiles() else { return [] }
        var stems = Set<String>()
        for url in urls {
            var name = url.lastPathComponent
            if name.lowercased().hasSuffix(".\(BlindCaptureCrypto.sealedExtension)") {
                name = String(name.dropLast(BlindCaptureCrypto.sealedExtension.count + 1))
            }
            let candidate = URL(fileURLWithPath: name)
            if FileClassifier.photoExtensions.contains(candidate.pathExtension.lowercased()) {
                stems.insert(candidate.deletingPathExtension().lastPathComponent.lowercased())
            }
        }
        return stems
    }

    // MARK: - Import (callback, background worker)

    func importFileAsync(
        sourceURL: URL,
        originalName: String?,
        mediaKind: VaultMediaKind,
        source: VaultItemSource,
        folderID: UUID? = nil,
        lensTag: String? = nil,
        recordedAt: Date = Date(),
        liveVideoURL: URL? = nil,
        expectedProfile: VaultProfile? = nil,
        completion: @escaping (Result<VaultItem, Error>) -> Void
    ) {
        workerQueue.async { [weak self] in
            let result: Result<VaultItem, Error>
            do {
                guard let self = self else {
                    throw VaultRepositoryError.locked
                }
                if let expectedProfile = expectedProfile, self.paths.profile != expectedProfile {
                    throw VaultRepositoryError.locked
                }
                let name = originalName ?? sourceURL.lastPathComponent
                let item = try self.importCoreLocked(
                    sourceURL: sourceURL,
                    originalName: name,
                    mediaKind: mediaKind,
                    source: source,
                    folderID: folderID,
                    lensTag: lensTag,
                    recordedAt: recordedAt,
                    liveVideoURL: liveVideoURL
                )
                result = .success(item)
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async {
                completion(result)
            }
        }
    }

    // MARK: - Folders

    func createFolder(
        name: String,
        category: VaultCategory,
        completion: @escaping (Result<VaultFolder, Error>) -> Void
    ) {
        workerQueue.async { [weak self] in
            let result: Result<VaultFolder, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                result = .success(try self.createFolderLocked(name: name, category: category))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func renameFolder(
        id: UUID,
        newName: String,
        completion: @escaping (Result<VaultFolder, Error>) -> Void
    ) {
        workerQueue.async { [weak self] in
            let result: Result<VaultFolder, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                result = .success(try self.renameFolderLocked(id: id, newName: newName))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Renames a single active item. The original extension is always kept so system
    /// previews and export classification stay intact; a dotted date or version number in
    /// the new name is treated as part of the stem, not as a replacement extension.
    func renameItem(
        id: UUID,
        newName: String,
        completion: @escaping (Result<VaultItem, Error>) -> Void
    ) {
        workerQueue.async { [weak self] in
            let result: Result<VaultItem, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                result = .success(try self.renameItemLocked(id: id, newName: newName))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func deleteFolder(
        id: UUID,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in try repo.deleteFolderLocked(id: id) }, completion: completion)
    }

    /// Deletes selected non-default folders and moves selected files into Recently Deleted
    /// in one index transaction, avoiding one encrypted index rewrite per folder.
    func deleteSelection(
        itemIDs: Set<UUID>,
        folderIDs: Set<UUID>,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in
            try repo.deleteSelectionLocked(itemIDs: itemIDs, folderIDs: folderIDs)
        }, completion: completion)
    }

    /// Moves all requested active items into one folder in a single index transaction
    /// (one encrypted index write and one UI refresh).
    func moveItems(
        ids: [UUID],
        toFolderID: UUID,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in
            try repo.moveItemsLocked(ids: Set(ids), toFolderID: toFolderID)
        }, completion: completion)
    }

    /// Moves active items into Recently Deleted without removing their encrypted blobs.
    func moveItemsToTrash(
        ids: Set<UUID>,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in try repo.moveItemsToTrashLocked(ids: ids) }, completion: completion)
    }

    /// Restores trashed items to their original folder when it still exists; otherwise
    /// restores them to the default folder of their category. Expired entries are purged
    /// instead of being restored.
    func restoreItems(
        ids: Set<UUID>,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in try repo.restoreItemsLocked(ids: ids) }, completion: completion)
    }

    /// Permanently removes items that are already in Recently Deleted. Active items are
    /// never touched, even if their identifiers are passed by mistake.
    func permanentlyDeleteTrashItems(
        ids: Set<UUID>,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in try repo.permanentlyDeleteTrashItemsLocked(ids: ids) }, completion: completion)
    }

    /// Permanently removes every item in Recently Deleted.
    func emptyTrash(
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        performWorkerOperation({ repo in try repo.emptyTrashLocked() }, completion: completion)
    }

    /// Permanently removes trashed items whose 30-day retention window has elapsed.
    /// Safe to call repeatedly; expired items are also purged on unlock.
    func purgeExpiredTrash(completion: ((Result<Void, Error>) -> Void)? = nil) {
        performWorkerOperation({ repo in
            _ = try repo.purgeExpiredTrashLocked(now: Date())
        }, completion: completion)
    }

    /// Runs a repository mutation on the serial worker queue and reports its result on main.
    private func performWorkerOperation(
        _ operation: @escaping (VaultRepository) throws -> Void,
        completion: ((Result<Void, Error>) -> Void)?
    ) {
        workerQueue.async { [weak self] in
            let result: Result<Void, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                try operation(self)
                result = .success(Void())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion?(result) }
        }
    }

    // MARK: - Thumbnails & decrypted viewing

    func loadThumbnail(for item: VaultItem, completion: @escaping (UIImage?) -> Void) {
        let cacheKey = item.id.uuidString as NSString
        if let cached = thumbnailCache.object(forKey: cacheKey) {
            DispatchQueue.main.async { completion(cached) }
            return
        }
        guard let thumbnailName = item.thumbnailFileName else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        workerQueue.async { [weak self] in
            var image: UIImage?
            if let self = self, let key = self.masterKey {
                let url = self.paths.thumbnailsDirectory.appendingPathComponent(thumbnailName)
                if let sealed = try? Data(contentsOf: url),
                   let plaintext = try? VaultCrypto.open(sealed, using: key, authenticating: Self.thumbnailAAD),
                   let decoded = UIImage(data: plaintext) {
                    self.thumbnailCache.setObject(decoded, forKey: cacheKey, cost: plaintext.count)
                    image = decoded
                }
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    func loadThumbnailAsync(for item: VaultItem) async -> UIImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            loadThumbnail(for: item) { image in
                continuation.resume(returning: image)
            }
        }
    }

    /// Decrypts a photo fully in memory; nothing is written to disk for photo viewing.
    func loadPhoto(for item: VaultItem, completion: @escaping (UIImage?) -> Void) {
        guard item.mediaKind == .photo else {
            DispatchQueue.main.async { completion(nil) }
            return
        }
        workerQueue.async { [weak self] in
            var image: UIImage?
            let opSessionID = self?.currentSessionID() ?? UUID()
            let isCancelled: () -> Bool = { [weak self] in
                guard let self = self else { return true }
                return self.currentSessionID() != opSessionID
            }
            if let self = self, !isCancelled(), let key = self.masterKey {
                let url = self.paths.filesDirectory.appendingPathComponent(item.displayedFileName)
                if let plaintext = try? VaultCrypto.decryptToData(
                    at: url,
                    using: key,
                    shouldCancel: isCancelled
                ), !isCancelled() {
                    let ext = (item.editedFileExtension ?? (item.originalName as NSString).pathExtension).lowercased()
                    image = Self.decodePhotoData(plaintext, preferEmbeddedThumbnail: ext == "dng")
                }
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    func loadPhotoAsync(for item: VaultItem) async -> UIImage? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UIImage?, Never>) in
            loadPhoto(for: item) { image in
                continuation.resume(returning: image)
            }
        }
    }

    /// Decodes photo bytes through ImageIO. For ProRAW DNG files this prefers the embedded
    /// preview so a 48MP RAW is not fully expanded for display or editing; `UIImage(data:)`
    /// and an ImageIO-generated thumbnail remain as fallbacks.
    private static func decodePhotoData(_ data: Data, preferEmbeddedThumbnail: Bool) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
            return UIImage(data: data)
        }
        if preferEmbeddedThumbnail {
            let embeddedOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: 4096
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, embeddedOptions as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        if let image = UIImage(data: data) {
            return image
        }
        let fallbackOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: 4096
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, fallbackOptions as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Decrypts any item into a `.complete`-protected file under `tmp/viewer`.
    /// The caller (or `removeViewerFile` / lock cleanup) must delete it as soon as possible.
    func prepareViewerFile(for item: VaultItem, completion: @escaping (Result<URL, Error>) -> Void) {
        let safeName = FileNames.sanitizedFileName(item.displayName, fallback: "preview.bin")
        let target = paths.viewerTempDirectory.appendingPathComponent("\(UUID().uuidString)_\(safeName)")
        workerQueue.async { [weak self] in
            let result: Result<URL, Error>
            let opSessionID = self?.currentSessionID() ?? UUID()
            let isCancelled: () -> Bool = { [weak self] in
                guard let self = self else { return true }
                return self.currentSessionID() != opSessionID
            }
            do {
                guard let self = self, !isCancelled(), let key = self.masterKey else {
                    throw VaultRepositoryError.locked
                }
                try SecureFileStore.createDirectory(at: self.paths.viewerTempDirectory)
                let source = self.paths.filesDirectory.appendingPathComponent(item.displayedFileName)
                try VaultCrypto.decryptFile(at: source, to: target, using: key, shouldCancel: isCancelled)
                if isCancelled() {
                    throw VaultRepositoryError.locked
                }
                result = .success(target)
            } catch {
                try? FileManager.default.removeItem(at: target)
                if isCancelled() || (error as? VaultCryptoError) == .cancelled {
                    result = .failure(VaultRepositoryError.locked)
                } else {
                    result = .failure(error)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func prepareViewerFileAsync(for item: VaultItem) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            prepareViewerFile(for: item) { result in
                continuation.resume(with: result)
            }
        }
    }

    /// Decrypts an auxiliary blob (for example a Live companion clip) into a protected
    /// temporary file under `tmp/viewer`. The caller must remove it with `removeViewerFile`.
    func prepareAuxiliaryViewerFile(
        encryptedFileName: String,
        originalName: String,
        completion: @escaping (Result<URL, Error>) -> Void
    ) {
        let safeName = FileNames.sanitizedFileName(originalName, fallback: "preview.bin")
        let target = paths.viewerTempDirectory.appendingPathComponent("\(UUID().uuidString)_\(safeName)")
        workerQueue.async { [weak self] in
            let result: Result<URL, Error>
            let opSessionID = self?.currentSessionID() ?? UUID()
            let isCancelled: () -> Bool = { [weak self] in
                guard let self = self else { return true }
                return self.currentSessionID() != opSessionID
            }
            do {
                guard let self = self, !isCancelled(), let key = self.masterKey else {
                    throw VaultRepositoryError.locked
                }
                try SecureFileStore.createDirectory(at: self.paths.viewerTempDirectory)
                let source = self.paths.filesDirectory.appendingPathComponent(encryptedFileName)
                try VaultCrypto.decryptFile(at: source, to: target, using: key, shouldCancel: isCancelled)
                if isCancelled() {
                    throw VaultRepositoryError.locked
                }
                result = .success(target)
            } catch {
                try? FileManager.default.removeItem(at: target)
                if isCancelled() || (error as? VaultCryptoError) == .cancelled {
                    result = .failure(VaultRepositoryError.locked)
                } else {
                    result = .failure(error)
                }
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func prepareAuxiliaryViewerFileAsync(encryptedFileName: String, originalName: String) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
            prepareAuxiliaryViewerFile(encryptedFileName: encryptedFileName, originalName: originalName) { result in
                continuation.resume(with: result)
            }
        }
    }

    func removeViewerFile(at url: URL) {
        guard VaultPaths.isInside(url, directory: paths.viewerTempDirectory) else { return }
        workerQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Called by the exporter from its own worker queue. Synchronous with the repository
    /// queue so it never observes a partially committed index or a cleared key. Without an
    /// override this decrypts the displayed version (edited copy when present).
    func decryptItem(_ item: VaultItem, encryptedFileName: String? = nil, to destinationURL: URL) throws {
        try syncOnWorker {
            let opSessionID = self.currentSessionID()
            let isCancelled: () -> Bool = { [weak self] in
                guard let self = self else { return true }
                return self.currentSessionID() != opSessionID
            }
            guard !isCancelled(), let key = self.masterKey else {
                throw VaultRepositoryError.locked
            }
            let fileName = encryptedFileName ?? item.displayedFileName
            let source = self.paths.filesDirectory.appendingPathComponent(fileName)
            do {
                try VaultCrypto.decryptFile(at: source, to: destinationURL, using: key, shouldCancel: isCancelled)
                if isCancelled() {
                    throw VaultRepositoryError.locked
                }
            } catch {
                if isCancelled() || (error as? VaultCryptoError) == .cancelled {
                    throw VaultRepositoryError.locked
                }
                throw error
            }
        }
    }

    // MARK: - Photo editing (non-destructive)

    /// Saves an edited (cropped/rotated) copy of a photo as a new encrypted blob. The
    /// original encrypted blob is never modified; the edited copy becomes the displayed version.
    func saveEditedPhoto(
        itemID: UUID,
        imageData: Data,
        fileExtension: String,
        completion: @escaping (Result<VaultItem, Error>) -> Void
    ) {
        workerQueue.async { [weak self] in
            let result: Result<VaultItem, Error>
            do {
                guard let self = self, let key = self.masterKey, let workingIndex = self.index else {
                    throw VaultRepositoryError.locked
                }
                guard let existing = workingIndex.items.first(where: { $0.id == itemID && !$0.isTrashed }) else {
                    throw VaultRepositoryError.itemNotFound
                }
                guard existing.mediaKind == .photo else {
                    throw VaultRepositoryError.storageFailure("只有照片支持编辑。")
                }
                guard !imageData.isEmpty else {
                    throw VaultRepositoryError.storageFailure("编辑后的图片数据为空。")
                }
                result = .success(try self.saveEditedPhotoLocked(
                    existing: existing,
                    imageData: imageData,
                    fileExtension: fileExtension,
                    key: key
                ))
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    /// Reverts a photo to its original version by deleting the encrypted edited copy.
    func revertEditedPhoto(itemID: UUID, completion: @escaping (Result<VaultItem, Error>) -> Void) {
        workerQueue.async { [weak self] in
            let result: Result<VaultItem, Error>
            do {
                guard let self = self, let key = self.masterKey, let workingIndex = self.index else {
                    throw VaultRepositoryError.locked
                }
                guard let existing = workingIndex.items.first(where: { $0.id == itemID && !$0.isTrashed }) else {
                    throw VaultRepositoryError.itemNotFound
                }
                if existing.editedFileName == nil {
                    result = .success(existing)
                } else {
                    result = .success(try self.revertEditedPhotoLocked(existing: existing, key: key))
                }
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func cleanupTransientDirectories(completion: (() -> Void)? = nil) {
        workerQueue.async { [weak self] in
            self?.paths.cleanTransientDirectories()
            DispatchQueue.main.async { completion?() }
        }
    }

    // MARK: - Private: unlock / index

    private func syncOnWorker<T>(_ work: () throws -> T) rethrows -> T {
        if DispatchQueue.getSpecific(key: workerKey) != nil {
            return try work()
        }
        return try workerQueue.sync(execute: work)
    }

    private func unlockLocked(with key: SymmetricKey) throws -> VaultIndex {
        let fm = FileManager.default
        do {
            try paths.prepare()
        } catch {
            throw VaultRepositoryError.storageFailure("无法准备安全存储目录：\(error.localizedDescription)")
        }
        SecureFileStore.hardenTree(at: paths.root)

        var loaded: VaultIndex
        if fm.fileExists(atPath: paths.indexFile.path) {
            do {
                let sealed = try Data(contentsOf: paths.indexFile)
                let plaintext = try VaultCrypto.open(sealed, using: key, authenticating: Self.indexAAD)
                loaded = try JSONDecoder().decode(VaultIndex.self, from: plaintext)
            } catch {
                throw VaultRepositoryError.storageFailure("图库索引无法解密或已损坏。")
            }
        } else {
            loaded = VaultIndex()
        }

        var changed = !fm.fileExists(atPath: paths.indexFile.path)
        for category in VaultCategory.allCases {
            if !loaded.folders.contains(where: { $0.isDefault && $0.category == category }) {
                loaded.folders.append(VaultFolder(name: Self.defaultFolderName, category: category, isDefault: true))
                changed = true
            }
        }

        // Repair active items whose folder was lost or belongs to another category.
        // Trashed items keep their original folder reference so restore can try it first.
        let validFolderIDs = Set(loaded.folders.map { $0.id })
        var repairedItems: [VaultItem] = []
        for var item in loaded.items {
            if item.isTrashed {
                repairedItems.append(item)
                continue
            }
            if validFolderIDs.contains(item.folderID) {
                repairedItems.append(item)
            } else if let fallback = loaded.folders.first(where: { $0.isDefault && $0.category == item.category }) {
                item.folderID = fallback.id
                repairedItems.append(item)
                changed = true
            } else {
                changed = true
            }
        }
        loaded.items = repairedItems
        loaded.version = 1

        // Permanently remove trashed items whose 30-day retention window already elapsed.
        let now = Date()
        let expiredItems = loaded.items.filter { Self.isTrashExpired($0, now: now) }
        if !expiredItems.isEmpty {
            let expiredIDs = Set(expiredItems.map { $0.id })
            loaded.items.removeAll { expiredIDs.contains($0.id) }
            changed = true
        }

        // Older builds could leave a Live companion clip as a standalone video item.
        // Attach it back to its photo so it never shows in Videos and follows the photo;
        // unmatched clips go to Recently Deleted unless their raw photo is still waiting
        // in `.work/camera` for the next recovery pass.
        let liveClipMigration = migrateStandaloneLiveClipsLocked(
            in: &loaded,
            pendingPhotoStems: pendingCameraPhotoStems()
        )
        changed = changed || liveClipMigration.changed

        masterKey = key
        index = loaded
        if changed {
            try saveIndexLocked()
        }
        // Remove blobs only after the updated index is safely committed.
        applyLiveClipMigrationDeletions(liveClipMigration)
        for item in expiredItems {
            removeItemBlobsLocked(item)
        }
        // Reclaim encrypted files and thumbnails left behind by a crash between blob
        // encryption and the index commit. Runs only on the serial worker queue during
        // unlock, so no import or edit can be in flight.
        cleanupOrphanedBlobsLocked(validItems: loaded.items)
        if paths.profile == .primary {
            // Make sure locked-state camera captures can be sealed with a public key whose
            // private half only the primary master key can unwrap.
            try? BlindCaptureCrypto.ensureKeyPair(masterKey: key)
        }
        return loaded
    }

    private func cleanupOrphanedBlobsLocked(validItems: [VaultItem]) {
        let fm = FileManager.default
        var referencedFiles = Set<String>()
        var referencedThumbs = Set<String>()
        for item in validItems {
            referencedFiles.insert(item.encryptedFileName)
            if let edited = item.editedFileName { referencedFiles.insert(edited) }
            if let live = item.liveVideoFileName { referencedFiles.insert(live) }
            if let thumb = item.thumbnailFileName { referencedThumbs.insert(thumb) }
        }
        if let files = try? fm.contentsOfDirectory(at: paths.filesDirectory, includingPropertiesForKeys: nil) {
            for url in files where url.pathExtension == "vlt" && !referencedFiles.contains(url.lastPathComponent) {
                try? fm.removeItem(at: url)
            }
        }
        if let thumbs = try? fm.contentsOfDirectory(at: paths.thumbnailsDirectory, includingPropertiesForKeys: nil) {
            for url in thumbs where url.pathExtension == "vltthumb" && !referencedThumbs.contains(url.lastPathComponent) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func saveIndexLocked() throws {
        guard let key = masterKey, let current = index else {
            throw VaultRepositoryError.locked
        }
        let plaintext: Data
        do {
            plaintext = try JSONEncoder().encode(current)
        } catch {
            throw VaultRepositoryError.storageFailure("无法编码图库索引。")
        }
        let sealed: Data
        do {
            sealed = try VaultCrypto.seal(plaintext, using: key, authenticating: Self.indexAAD)
        } catch {
            throw VaultRepositoryError.storageFailure("无法加密图库索引：\(error.localizedDescription)")
        }
        do {
            try SecureFileStore.writeAtomicallyProtected(sealed, to: paths.indexFile)
        } catch {
            throw VaultRepositoryError.storageFailure("无法保存图库索引：\(error.localizedDescription)")
        }
    }

    private func publishLocked() {
        guard let current = index else { return }
        let foldersCopy = current.folders
        let split = Self.splitItems(current.items)
        let itemsCopy = split.active
        let trashedCopy = split.trashed
        let apply: () -> Void = { [weak self] in
            // A queued publish must never repopulate the UI after a hard lock has cleared it.
            guard let self = self, self.isUnlocked else { return }
            if self.folders != foldersCopy {
                self.folders = foldersCopy
            }
            if self.items != itemsCopy {
                self.items = itemsCopy
            }
            if self.trashedItems != trashedCopy {
                self.trashedItems = trashedCopy
            }
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async { apply() }
        }
    }

    // MARK: - Private: import

    private func resolveFolderIDLocked(
        _ requested: UUID?,
        category: VaultCategory,
        index workingIndex: inout VaultIndex
    ) -> UUID {
        if let requested = requested,
           let folder = workingIndex.folders.first(where: { $0.id == requested && $0.category == category }) {
            return folder.id
        }
        if let existingDefault = workingIndex.folders.first(where: { $0.isDefault && $0.category == category }) {
            return existingDefault.id
        }
        let folder = VaultFolder(name: Self.defaultFolderName, category: category, isDefault: true)
        workingIndex.folders.append(folder)
        return folder.id
    }

    private func importCoreLocked(
        sourceURL: URL,
        originalName: String,
        mediaKind: VaultMediaKind,
        source: VaultItemSource,
        folderID: UUID?,
        lensTag: String?,
        recordedAt: Date,
        liveVideoURL: URL? = nil
    ) throws -> VaultItem {
        let opSessionID = currentSessionID()
        let isCancelled: () -> Bool = { [weak self] in
            guard let self = self else { return true }
            return self.currentSessionID() != opSessionID
        }
        guard !isCancelled(), let key = masterKey, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw VaultRepositoryError.storageFailure("找不到待导入的临时文件。")
        }
        let category = FileClassifier.category(for: mediaKind)
        let safeName = FileNames.sanitizedFileName(originalName, fallback: "未命名文件")
        let itemID = UUID()
        let encryptedName = "\(itemID.uuidString).vlt"
        let encryptedURL = paths.filesDirectory.appendingPathComponent(encryptedName)

        do {
            try VaultCrypto.encryptFile(at: sourceURL, to: encryptedURL, using: key, shouldCancel: isCancelled)
        } catch {
            try? fm.removeItem(at: encryptedURL)
            if isCancelled() || (error as? VaultCryptoError) == .cancelled {
                throw VaultRepositoryError.locked
            }
            throw VaultRepositoryError.storageFailure("加密“\(safeName)”失败：\(error.localizedDescription)")
        }

        // The Live companion (system `.mov` or legacy silent `.mp4`) is optional: if it
        // fails to encrypt, the photo is still imported normally.
        var liveVideoName: String?
        var liveVideoExtension: String?
        var liveVideoBlobURL: URL?
        if let liveVideoURL = liveVideoURL, fm.fileExists(atPath: liveVideoURL.path) {
            let candidateName = "\(UUID().uuidString).vlt"
            let candidateURL = paths.filesDirectory.appendingPathComponent(candidateName)
            do {
                try VaultCrypto.encryptFile(at: liveVideoURL, to: candidateURL, using: key, shouldCancel: isCancelled)
                if isCancelled() {
                    throw VaultCryptoError.cancelled
                }
                liveVideoName = candidateName
                liveVideoExtension = liveVideoURL.pathExtension.lowercased()
                liveVideoBlobURL = candidateURL
            } catch {
                try? fm.removeItem(at: candidateURL)
                if isCancelled() || (error as? VaultCryptoError) == .cancelled {
                    try? fm.removeItem(at: encryptedURL)
                    throw VaultRepositoryError.locked
                }
            }
        }

        var thumbnailName: String?
        if let generated = makeEncryptedThumbnailLocked(
            for: sourceURL,
            mediaKind: mediaKind,
            key: key,
            shouldCancel: isCancelled
        ) {
            thumbnailName = generated
        }
        if isCancelled() {
            try? fm.removeItem(at: encryptedURL)
            if let liveVideoBlobURL = liveVideoBlobURL {
                try? fm.removeItem(at: liveVideoBlobURL)
            }
            if let thumbnailName = thumbnailName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
            }
            throw VaultRepositoryError.locked
        }

        let metadata = ThumbnailGenerator.extractMetadata(
            for: sourceURL,
            mediaKind: mediaKind,
            shouldCancel: isCancelled
        )
        if isCancelled() {
            try? fm.removeItem(at: encryptedURL)
            if let liveVideoBlobURL = liveVideoBlobURL {
                try? fm.removeItem(at: liveVideoBlobURL)
            }
            if let thumbnailName = thumbnailName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
            }
            throw VaultRepositoryError.locked
        }
        let attributes = try? fm.attributesOfItem(atPath: sourceURL.path)
        let fileSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
        let targetFolderID = resolveFolderIDLocked(folderID, category: category, index: &workingIndex)

        let item = VaultItem(
            id: itemID,
            originalName: safeName,
            category: category,
            mediaKind: mediaKind,
            encryptedFileName: encryptedName,
            thumbnailFileName: thumbnailName,
            folderID: targetFolderID,
            fileSize: fileSize,
            createdAt: recordedAt,
            source: source,
            lensTag: lensTag,
            durationSeconds: metadata.durationSeconds,
            pixelWidth: metadata.pixelWidth,
            pixelHeight: metadata.pixelHeight,
            liveVideoFileName: liveVideoName,
            liveVideoFileExtension: liveVideoExtension
        )
        workingIndex.items.append(item)
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.items.removeAll { $0.id == itemID }
            index = workingIndex
            try? fm.removeItem(at: encryptedURL)
            if let liveVideoBlobURL = liveVideoBlobURL {
                try? fm.removeItem(at: liveVideoBlobURL)
            }
            if let thumbnailName = thumbnailName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
            }
            if isCancelled() || (error as? VaultRepositoryError) == .locked {
                throw VaultRepositoryError.locked
            }
            throw error
        }
        publishLocked()
        return item
    }

    private func saveEditedPhotoLocked(
        existing: VaultItem,
        imageData: Data,
        fileExtension: String,
        key: SymmetricKey
    ) throws -> VaultItem {
        guard var workingIndex = index else { throw VaultRepositoryError.locked }
        guard let position = workingIndex.items.firstIndex(where: { $0.id == existing.id && !$0.isTrashed }) else {
            throw VaultRepositoryError.itemNotFound
        }
        let fm = FileManager.default
        let normalizedExtension = fileExtension.isEmpty ? "jpg" : fileExtension
        let newBlobName = "\(UUID().uuidString).vlt"
        let newBlobURL = paths.filesDirectory.appendingPathComponent(newBlobName)
        var createdThumbURL: URL?

        do {
            // Encrypt straight from memory: the edited image never touches disk as plaintext.
            try VaultCrypto.encryptData(imageData, to: newBlobURL, using: key)
            let thumbName = makeEncryptedThumbnailLocked(fromPhotoData: imageData, key: key)
            if let thumbName = thumbName {
                createdThumbURL = paths.thumbnailsDirectory.appendingPathComponent(thumbName)
            }

            var updated = existing
            updated.editedFileName = newBlobName
            updated.editedFileExtension = normalizedExtension
            updated.fileSize = Int64(imageData.count)
            updated.thumbnailFileName = thumbName
            workingIndex.items[position] = updated
            index = workingIndex
            do {
                try saveIndexLocked()
            } catch {
                workingIndex.items[position] = existing
                index = workingIndex
                throw error
            }

            if let oldEditedName = existing.editedFileName {
                try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(oldEditedName))
            }
            if let oldThumbName = existing.thumbnailFileName, oldThumbName != thumbName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(oldThumbName))
            }
            thumbnailCache.removeObject(forKey: existing.id.uuidString as NSString)
            publishLocked()
            return updated
        } catch {
            try? fm.removeItem(at: newBlobURL)
            if let createdThumbURL = createdThumbURL,
               createdThumbURL.lastPathComponent != existing.thumbnailFileName {
                try? fm.removeItem(at: createdThumbURL)
            }
            throw error
        }
    }

    private func revertEditedPhotoLocked(existing: VaultItem, key: SymmetricKey) throws -> VaultItem {
        guard var workingIndex = index else { throw VaultRepositoryError.locked }
        guard let position = workingIndex.items.firstIndex(where: { $0.id == existing.id && !$0.isTrashed }) else {
            throw VaultRepositoryError.itemNotFound
        }
        guard let oldEditedName = existing.editedFileName else { return existing }
        let fm = FileManager.default
        try SecureFileStore.createDirectory(at: paths.stagingDirectory)
        let originalURL = paths.filesDirectory.appendingPathComponent(existing.encryptedFileName)
        let originalExtension = (existing.originalName as NSString).pathExtension
        let stagingExtension = originalExtension.isEmpty ? "jpg" : originalExtension
        let stagingURL = paths.stagingDirectory.appendingPathComponent("revert-\(UUID().uuidString).\(stagingExtension)")
        var createdThumbURL: URL?
        let opSessionID = currentSessionID()
        let isCancelled: () -> Bool = { [weak self] in
            guard let self = self else { return true }
            return self.currentSessionID() != opSessionID
        }

        do {
            do {
                try VaultCrypto.decryptFile(
                    at: originalURL,
                    to: stagingURL,
                    using: key,
                    shouldCancel: isCancelled
                )
                if isCancelled() {
                    throw VaultRepositoryError.locked
                }
            } catch {
                if isCancelled() || (error as? VaultCryptoError) == .cancelled {
                    throw VaultRepositoryError.locked
                }
                throw error
            }
            let originalAttributes = try? fm.attributesOfItem(atPath: stagingURL.path)
            let originalSize = (originalAttributes?[.size] as? NSNumber)?.int64Value ?? existing.fileSize
            let thumbName = makeEncryptedThumbnailLocked(for: stagingURL, mediaKind: .photo, key: key)
            if let thumbName = thumbName {
                createdThumbURL = paths.thumbnailsDirectory.appendingPathComponent(thumbName)
            }

            var updated = existing
            updated.editedFileName = nil
            updated.editedFileExtension = nil
            updated.fileSize = originalSize
            updated.thumbnailFileName = thumbName
            workingIndex.items[position] = updated
            index = workingIndex
            do {
                try saveIndexLocked()
            } catch {
                workingIndex.items[position] = existing
                index = workingIndex
                throw error
            }

            try? fm.removeItem(at: stagingURL)
            try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(oldEditedName))
            if let oldThumbName = existing.thumbnailFileName, oldThumbName != thumbName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(oldThumbName))
            }
            thumbnailCache.removeObject(forKey: existing.id.uuidString as NSString)
            publishLocked()
            return updated
        } catch {
            try? fm.removeItem(at: stagingURL)
            if let createdThumbURL = createdThumbURL,
               createdThumbURL.lastPathComponent != existing.thumbnailFileName {
                try? fm.removeItem(at: createdThumbURL)
            }
            throw error
        }
    }

    /// Removes every encrypted blob owned by an item (original, edited copy, Live clip,
    /// thumbnail). Used only after an item permanently leaves Recently Deleted.
    private func removeItemBlobsLocked(_ item: VaultItem) {
        let fm = FileManager.default
        thumbnailCache.removeObject(forKey: item.id.uuidString as NSString)
        try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(item.encryptedFileName))
        if let editedName = item.editedFileName {
            try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(editedName))
        }
        if let liveName = item.liveVideoFileName {
            try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(liveName))
        }
        if let thumbnailName = item.thumbnailFileName {
            try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
        }
    }

    private func makeEncryptedThumbnailLocked(
        for sourceURL: URL,
        mediaKind: VaultMediaKind,
        key: SymmetricKey,
        shouldCancel: (() -> Bool)? = nil
    ) -> String? {
        guard mediaKind != .document else { return nil }
        guard let image = ThumbnailGenerator.makeThumbnail(
            for: sourceURL,
            mediaKind: mediaKind,
            shouldCancel: shouldCancel
        ),
              let jpeg = image.jpegData(compressionQuality: 0.72) else {
            return nil
        }
        do {
            let sealed = try VaultCrypto.seal(jpeg, using: key, authenticating: Self.thumbnailAAD)
            let name = "\(UUID().uuidString).vltthumb"
            let url = paths.thumbnailsDirectory.appendingPathComponent(name)
            try SecureFileStore.writeProtected(sealed, to: url)
            return name
        } catch {
            return nil
        }
    }

    private func makeEncryptedThumbnailLocked(
        fromPhotoData data: Data,
        key: SymmetricKey
    ) -> String? {
        guard let image = ThumbnailGenerator.makePhotoThumbnail(from: data),
              let jpeg = image.jpegData(compressionQuality: 0.72) else {
            return nil
        }
        do {
            let sealed = try VaultCrypto.seal(jpeg, using: key, authenticating: Self.thumbnailAAD)
            let name = "\(UUID().uuidString).vltthumb"
            let url = paths.thumbnailsDirectory.appendingPathComponent(name)
            try SecureFileStore.writeProtected(sealed, to: url)
            return name
        } catch {
            return nil
        }
    }

    // MARK: - Private: folders / items

    private func createFolderLocked(name: String, category: VaultCategory) throws -> VaultFolder {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let validated = try Self.validatedFolderName(name, category: category, existing: workingIndex.folders, excluding: nil)
        let folder = VaultFolder(name: validated, category: category, isDefault: false)
        workingIndex.folders.append(folder)
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.folders.removeAll { $0.id == folder.id }
            index = workingIndex
            throw error
        }
        publishLocked()
        return folder
    }

    private func renameItemLocked(id: UUID, newName: String) throws -> VaultItem {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        guard let position = workingIndex.items.firstIndex(where: { $0.id == id && !$0.isTrashed }) else {
            throw VaultRepositoryError.itemNotFound
        }
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VaultRepositoryError.invalidName("文件名不能为空。")
        }
        guard trimmed.count <= 120 else {
            throw VaultRepositoryError.invalidName("文件名不能超过 120 个字符。")
        }
        guard trimmed != ".", trimmed != ".." else {
            throw VaultRepositoryError.invalidName("文件名无效。")
        }
        for scalar in trimmed.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                throw VaultRepositoryError.invalidName("文件名不能包含 /、\\、: 或控制字符。")
            }
        }

        let existing = workingIndex.items[position]
        let originalExt = (existing.originalName as NSString).pathExtension
        let editedExt = existing.isEdited
            ? (existing.editedFileExtension ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        // The visible name uses the edited copy's extension, while `originalName` must
        // keep the untouched original blob's extension so reverting an edit stays correct.
        let visibleExt = editedExt.isEmpty ? originalExt : editedExt
        let candidateExt = (trimmed as NSString).pathExtension
        let matchesVisibleExt = !visibleExt.isEmpty
            && candidateExt.caseInsensitiveCompare(visibleExt) == .orderedSame
        let matchesOriginalExt = !originalExt.isEmpty
            && candidateExt.caseInsensitiveCompare(originalExt) == .orderedSame
        let stem: String
        if matchesVisibleExt || matchesOriginalExt {
            // The user explicitly typed a known extension (ignoring case); keep one copy.
            stem = (trimmed as NSString).deletingPathExtension
        } else {
            // Dates or version numbers such as "2026.12.18" are part of the stem.
            stem = trimmed
        }
        let preservedExt = originalExt.isEmpty ? editedExt : originalExt
        let finalRawName: String
        if preservedExt.isEmpty || stem.isEmpty {
            finalRawName = trimmed
        } else {
            // Always keep the extension so previews, export and EXIF stripping work.
            finalRawName = "\(stem).\(preservedExt)"
        }
        let safeName = FileNames.sanitizedFileName(finalRawName, fallback: existing.originalName)

        var updated = existing
        updated.originalName = safeName
        workingIndex.items[position] = updated
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.items[position] = existing
            index = workingIndex
            throw error
        }
        publishLocked()
        return updated
    }

    private func renameFolderLocked(id: UUID, newName: String) throws -> VaultFolder {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        guard let position = workingIndex.folders.firstIndex(where: { $0.id == id }) else {
            throw VaultRepositoryError.folderNotFound
        }
        let existing = workingIndex.folders[position]
        guard !existing.isDefault else {
            throw VaultRepositoryError.defaultFolderProtected
        }
        let validated = try Self.validatedFolderName(newName, category: existing.category, existing: workingIndex.folders, excluding: id)
        let renamed = VaultFolder(id: existing.id, name: validated, category: existing.category, isDefault: false, createdAt: existing.createdAt)
        workingIndex.folders[position] = renamed
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.folders[position] = existing
            index = workingIndex
            throw error
        }
        publishLocked()
        return renamed
    }

    private func deleteFolderLocked(id: UUID) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        guard let folder = workingIndex.folders.first(where: { $0.id == id }) else {
            throw VaultRepositoryError.folderNotFound
        }
        guard !folder.isDefault else {
            throw VaultRepositoryError.defaultFolderProtected
        }
        let previousIndex = workingIndex
        let now = Date()
        workingIndex.folders.removeAll { $0.id == id }
        // Deleting a folder keeps its encrypted files recoverable through Recently Deleted.
        // The folder itself is removed; restored files fall back to the default folder.
        for position in workingIndex.items.indices where workingIndex.items[position].folderID == id && !workingIndex.items[position].isTrashed {
            workingIndex.items[position].deletedAt = now
        }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        publishLocked()
    }

    private func deleteSelectionLocked(itemIDs: Set<UUID>, folderIDs: Set<UUID>, now: Date = Date()) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let deletableFolderIDs = Set(
            workingIndex.folders
                .filter { folderIDs.contains($0.id) && !$0.isDefault }
                .map { $0.id }
        )
        guard !itemIDs.isEmpty || !deletableFolderIDs.isEmpty else { return }

        let previousIndex = workingIndex
        workingIndex.folders.removeAll { deletableFolderIDs.contains($0.id) }
        var changed = !deletableFolderIDs.isEmpty
        for position in workingIndex.items.indices {
            let item = workingIndex.items[position]
            guard !item.isTrashed else { continue }
            if itemIDs.contains(item.id) || deletableFolderIDs.contains(item.folderID) {
                workingIndex.items[position].deletedAt = now
                changed = true
            }
        }
        guard changed else { return }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        publishLocked()
    }

    private func moveItemsLocked(ids: Set<UUID>, toFolderID: UUID) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        guard let destination = workingIndex.folders.first(where: { $0.id == toFolderID }) else {
            throw VaultRepositoryError.folderNotFound
        }
        guard !ids.isEmpty else { return }
        for id in ids {
            guard let position = workingIndex.items.firstIndex(where: { $0.id == id && !$0.isTrashed }) else {
                throw VaultRepositoryError.itemNotFound
            }
            guard workingIndex.items[position].category == destination.category else {
                throw VaultRepositoryError.invalidMove
            }
        }
        let previousIndex = workingIndex
        var changed = false
        for position in workingIndex.items.indices {
            let item = workingIndex.items[position]
            guard ids.contains(item.id), !item.isTrashed else { continue }
            if item.folderID != destination.id {
                workingIndex.items[position].folderID = destination.id
                changed = true
            }
        }
        guard changed else { return }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        publishLocked()
    }

    private func moveItemsToTrashLocked(ids: Set<UUID>, now: Date = Date()) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let previousIndex = workingIndex
        var changed = false
        for position in workingIndex.items.indices
        where ids.contains(workingIndex.items[position].id) && !workingIndex.items[position].isTrashed {
            workingIndex.items[position].deletedAt = now
            changed = true
        }
        guard changed else { return }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        publishLocked()
    }

    private func restoreItemsLocked(ids: Set<UUID>, now: Date = Date()) throws {
        // Expired entries must never be resurrected if the sheet stayed open past their
        // deadline. Purge them first; any requested ID that expired is simply discarded.
        _ = try purgeExpiredTrashLocked(now: now)
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let previousIndex = workingIndex
        var changed = false
        for position in workingIndex.items.indices {
            guard ids.contains(workingIndex.items[position].id),
                  workingIndex.items[position].isTrashed else { continue }
            workingIndex.items[position].deletedAt = nil
            changed = true

            let category = workingIndex.items[position].category
            let folderID = workingIndex.items[position].folderID
            let folderExists = workingIndex.folders.contains { $0.id == folderID && $0.category == category }
            guard !folderExists else { continue }

            let fallbackID: UUID
            if let fallback = workingIndex.folders.first(where: { $0.isDefault && $0.category == category }) {
                fallbackID = fallback.id
            } else {
                let folder = VaultFolder(name: Self.defaultFolderName, category: category, isDefault: true)
                workingIndex.folders.append(folder)
                fallbackID = folder.id
            }
            workingIndex.items[position].folderID = fallbackID
        }
        guard changed else { return }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        publishLocked()
    }

    private func permanentlyDeleteTrashItemsLocked(ids: Set<UUID>) throws {
        guard let workingIndex = index else { throw VaultRepositoryError.locked }
        let removedItems = workingIndex.items.filter { ids.contains($0.id) && $0.isTrashed }
        try permanentlyRemoveLocked(removedItems)
    }

    private func emptyTrashLocked() throws {
        guard let workingIndex = index else { throw VaultRepositoryError.locked }
        let removedItems = workingIndex.items.filter { $0.isTrashed }
        try permanentlyRemoveLocked(removedItems)
    }

    @discardableResult
    private func purgeExpiredTrashLocked(now: Date = Date()) throws -> Bool {
        guard masterKey != nil, let workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let expiredItems = workingIndex.items.filter { Self.isTrashExpired($0, now: now) }
        guard !expiredItems.isEmpty else { return false }
        try permanentlyRemoveLocked(expiredItems)
        return true
    }

    /// Removes items from the index, commits it, and only then deletes their encrypted
    /// blobs. Used exclusively after an item permanently leaves Recently Deleted.
    private func permanentlyRemoveLocked(_ items: [VaultItem]) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        guard !items.isEmpty else { return }
        let previousIndex = workingIndex
        let removedIDs = Set(items.map { $0.id })
        workingIndex.items.removeAll { removedIDs.contains($0.id) }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        for item in items {
            removeItemBlobsLocked(item)
        }
        publishLocked()
    }

    private static func validatedFolderName(
        _ raw: String,
        category: VaultCategory,
        existing: [VaultFolder],
        excluding excludedID: UUID?
    ) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw VaultRepositoryError.invalidName("文件夹名称不能为空。")
        }
        guard trimmed.count <= 60 else {
            throw VaultRepositoryError.invalidName("文件夹名称不能超过 60 个字符。")
        }
        guard trimmed != ".", trimmed != ".." else {
            throw VaultRepositoryError.invalidName("文件夹名称无效。")
        }
        for scalar in trimmed.unicodeScalars {
            if scalar == "/" || scalar == "\\" || scalar == ":" || CharacterSet.controlCharacters.contains(scalar) {
                throw VaultRepositoryError.invalidName("文件夹名称不能包含 /、\\、: 或控制字符。")
            }
        }
        let duplicate = existing.contains { folder in
            guard folder.category == category, folder.id != excludedID else { return false }
            return folder.name.compare(trimmed, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
        }
        guard !duplicate else {
            throw VaultRepositoryError.duplicateFolderName
        }
        return trimmed
    }
}
