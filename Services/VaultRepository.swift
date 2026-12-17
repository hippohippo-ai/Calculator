import Foundation
import UIKit
import AVFoundation
import CryptoKit

enum VaultRepositoryError: LocalizedError {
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

    static let indexAAD = Data("Calculator.Vault.Index.v1".utf8)
    static let thumbnailAAD = Data("Calculator.Vault.Thumbnail.v1".utf8)

    @Published private(set) var items: [VaultItem] = []
    @Published private(set) var folders: [VaultFolder] = []
    @Published private(set) var isUnlocked = false

    let paths: VaultPaths

    private let workerQueue = DispatchQueue(label: "com.discreetvault.vault.repository", qos: .userInitiated)
    private let workerKey = DispatchSpecificKey<UInt8>()
    private var masterKey: SymmetricKey?
    private var index: VaultIndex?
    private let thumbnailCache = NSCache<NSString, UIImage>()

    init(paths: VaultPaths) {
        self.paths = paths
        workerQueue.setSpecific(key: workerKey, value: 1)
        thumbnailCache.countLimit = 160
        thumbnailCache.totalCostLimit = 48 * 1024 * 1024
    }

    // MARK: - Session lifecycle

    /// Main-thread friendly. Loads and validates the encrypted index, repairs missing
    /// default folders, and publishes `folders`/`items` synchronously when called on main.
    func unlock(with masterKey: SymmetricKey) throws {
        let snapshot: VaultIndex = try syncOnWorker {
            try self.unlockLocked(with: masterKey)
        }
        let apply: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.folders = snapshot.folders
            self.items = snapshot.items
            self.isUnlocked = true
        }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async { apply() }
        }
    }

    /// Drops the master key, index and decrypted thumbnail cache. Waits for any in-flight
    /// repository write/import on the worker queue to finish first.
    func lock() {
        let reset: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.masterKey = nil
            self.index = nil
            self.thumbnailCache.removeAllObjects()
        }
        if DispatchQueue.getSpecific(key: workerKey) != nil {
            reset()
        } else {
            workerQueue.sync(execute: reset)
        }
        let clearPublished: () -> Void = { [weak self] in
            guard let self = self else { return }
            self.isUnlocked = false
            self.folders = []
            self.items = []
        }
        if Thread.isMainThread {
            clearPublished()
        } else {
            DispatchQueue.main.async { clearPublished() }
        }
    }

    func defaultFolder(for category: VaultCategory) -> VaultFolder? {
        folders.first(where: { $0.isDefault && $0.category == category })
    }

    func itemCount(inFolder folderID: UUID) -> Int {
        items.reduce(0) { $0 + ($1.folderID == folderID ? 1 : 0) }
    }

    // MARK: - Pending camera recovery

    /// Imports raw camera files left in `.work/camera` by an interrupted background
    /// transition or a locked-device import failure. Successful files are removed;
    /// files that still cannot be read stay for the next unlock.
    func recoverPendingWorkingFiles() {
        workerQueue.async { [weak self] in
            guard let self = self, self.masterKey != nil else { return }
            let fm = FileManager.default
            guard let urls = try? fm.contentsOfDirectory(
                at: self.paths.cameraWorkDirectory,
                includingPropertiesForKeys: nil,
                options: []
            ) else { return }
            for url in urls.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory), !isDirectory.boolValue else { continue }
                let ext = url.pathExtension.lowercased()
                let mediaKind: VaultMediaKind
                if ["mp4", "mov", "m4v"].contains(ext) {
                    mediaKind = .video
                } else if ["heic", "jpg", "jpeg"].contains(ext) {
                    mediaKind = .photo
                } else {
                    continue
                }
                let stem = url.deletingPathExtension().lastPathComponent
                let lens = CameraLens.allCases.first { stem.hasSuffix("_\($0.shortTag)") }
                let name = FileNames.sanitizedFileName(url.lastPathComponent, fallback: "恢复的拍摄文件")
                do {
                    _ = try self.importCoreLocked(
                        sourceURL: url,
                        originalName: name,
                        mediaKind: mediaKind,
                        source: .camera,
                        folderID: nil,
                        lensTag: lens?.shortTag,
                        recordedAt: Date()
                    )
                    try? fm.removeItem(at: url)
                } catch {
                    // Data Protection may still block access. Retry on the next unlock.
                }
            }
        }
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
        completion: @escaping (Result<VaultItem, Error>) -> Void
    ) {
        workerQueue.async { [weak self] in
            let result: Result<VaultItem, Error>
            do {
                guard let self = self else {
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
                    recordedAt: recordedAt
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

    func deleteFolder(
        id: UUID,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        workerQueue.async { [weak self] in
            let result: Result<Void, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                try self.deleteFolderLocked(id: id)
                result = .success(Void())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion?(result) }
        }
    }

    func moveItem(
        id: UUID,
        toFolderID: UUID,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        workerQueue.async { [weak self] in
            let result: Result<Void, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                try self.moveItemLocked(id: id, toFolderID: toFolderID)
                result = .success(Void())
            } catch {
                result = .failure(error)
            }
            DispatchQueue.main.async { completion?(result) }
        }
    }

    func deleteItems(
        ids: Set<UUID>,
        completion: ((Result<Void, Error>) -> Void)? = nil
    ) {
        workerQueue.async { [weak self] in
            let result: Result<Void, Error>
            do {
                guard let self = self else { throw VaultRepositoryError.locked }
                try self.deleteItemsLocked(ids: ids)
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
            if let self = self, let key = self.masterKey {
                let url = self.paths.filesDirectory.appendingPathComponent(item.encryptedFileName)
                if let plaintext = try? VaultCrypto.decryptToData(at: url, using: key) {
                    image = UIImage(data: plaintext)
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

    /// Decrypts any item into a `.complete`-protected file under `tmp/viewer`.
    /// The caller (or `removeViewerFile` / lock cleanup) must delete it as soon as possible.
    func prepareViewerFile(for item: VaultItem, completion: @escaping (Result<URL, Error>) -> Void) {
        let safeName = FileNames.sanitizedFileName(item.originalName, fallback: "preview.bin")
        let target = paths.viewerTempDirectory.appendingPathComponent("\(UUID().uuidString)_\(safeName)")
        workerQueue.async { [weak self] in
            let result: Result<URL, Error>
            do {
                guard let self = self, let key = self.masterKey else {
                    throw VaultRepositoryError.locked
                }
                try SecureFileStore.createDirectory(at: self.paths.viewerTempDirectory)
                let source = self.paths.filesDirectory.appendingPathComponent(item.encryptedFileName)
                try VaultCrypto.decryptFile(at: source, to: target, using: key)
                result = .success(target)
            } catch {
                try? FileManager.default.removeItem(at: target)
                result = .failure(error)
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

    func removeViewerFile(at url: URL) {
        guard VaultPaths.isInside(url, directory: paths.viewerTempDirectory) else { return }
        workerQueue.async {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Called by the exporter from its own worker queue. Synchronous with the repository
    /// queue so it never observes a partially committed index or a cleared key.
    func decryptItem(_ item: VaultItem, to destinationURL: URL) throws {
        try syncOnWorker {
            guard let key = self.masterKey else {
                throw VaultRepositoryError.locked
            }
            let source = self.paths.filesDirectory.appendingPathComponent(item.encryptedFileName)
            try VaultCrypto.decryptFile(at: source, to: destinationURL, using: key)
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

        // Repair items whose folder was lost or belongs to another category.
        let validFolderIDs = Set(loaded.folders.map { $0.id })
        var repairedItems: [VaultItem] = []
        for var item in loaded.items {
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

        masterKey = key
        index = loaded
        if changed {
            try saveIndexLocked()
        }
        return loaded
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
        let itemsCopy = current.items
        let apply: () -> Void = { [weak self] in
            guard let self = self else { return }
            if self.folders != foldersCopy {
                self.folders = foldersCopy
            }
            if self.items != itemsCopy {
                self.items = itemsCopy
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
        recordedAt: Date
    ) throws -> VaultItem {
        guard let key = masterKey, var workingIndex = index else {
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
            try VaultCrypto.encryptFile(at: sourceURL, to: encryptedURL, using: key)
        } catch {
            try? fm.removeItem(at: encryptedURL)
            throw VaultRepositoryError.storageFailure("加密“\(safeName)”失败：\(error.localizedDescription)")
        }

        var thumbnailName: String?
        if let generated = makeEncryptedThumbnailLocked(for: sourceURL, mediaKind: mediaKind, key: key) {
            thumbnailName = generated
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
            durationSeconds: nil,
            pixelWidth: nil,
            pixelHeight: nil
        )
        workingIndex.items.append(item)
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.items.removeAll { $0.id == itemID }
            index = workingIndex
            try? fm.removeItem(at: encryptedURL)
            if let thumbnailName = thumbnailName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
            }
            throw error
        }
        publishLocked()
        return item
    }

    private func makeEncryptedThumbnailLocked(
        for sourceURL: URL,
        mediaKind: VaultMediaKind,
        key: SymmetricKey
    ) -> String? {
        guard mediaKind != .document else { return nil }
        guard let image = ThumbnailGenerator.makeThumbnail(for: sourceURL, mediaKind: mediaKind),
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
        let removedItems = workingIndex.items.filter { $0.folderID == id }
        workingIndex.folders.removeAll { $0.id == id }
        workingIndex.items.removeAll { $0.folderID == id }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            index = previousIndex
            throw error
        }
        // Remove encrypted blobs after the index commit. Orphaned encrypted blobs are
        // inaccessible, and failures here must not break deletion of the folder record.
        let fm = FileManager.default
        for item in removedItems {
            try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(item.encryptedFileName))
            if let thumbnailName = item.thumbnailFileName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
            }
        }
        publishLocked()
    }

    private func moveItemLocked(id: UUID, toFolderID: UUID) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        guard let itemPosition = workingIndex.items.firstIndex(where: { $0.id == id }) else {
            throw VaultRepositoryError.itemNotFound
        }
        guard let destination = workingIndex.folders.first(where: { $0.id == toFolderID }) else {
            throw VaultRepositoryError.folderNotFound
        }
        let item = workingIndex.items[itemPosition]
        guard destination.category == item.category else {
            throw VaultRepositoryError.invalidMove
        }
        guard item.folderID != destination.id else { return }
        let previousFolderID = item.folderID
        workingIndex.items[itemPosition].folderID = destination.id
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            workingIndex.items[itemPosition].folderID = previousFolderID
            index = workingIndex
            throw error
        }
        publishLocked()
    }

    private func deleteItemsLocked(ids: Set<UUID>) throws {
        guard masterKey != nil, var workingIndex = index else {
            throw VaultRepositoryError.locked
        }
        let previousIndex = workingIndex
        let removedItems = workingIndex.items.filter { ids.contains($0.id) }
        guard !removedItems.isEmpty else { return }
        workingIndex.items.removeAll { ids.contains($0.id) }
        index = workingIndex
        do {
            try saveIndexLocked()
        } catch {
            // Restore the exact previous order; none of the removed files were touched.
            index = previousIndex
            throw error
        }
        let fm = FileManager.default
        for item in removedItems {
            try? fm.removeItem(at: paths.filesDirectory.appendingPathComponent(item.encryptedFileName))
            if let thumbnailName = item.thumbnailFileName {
                try? fm.removeItem(at: paths.thumbnailsDirectory.appendingPathComponent(thumbnailName))
            }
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
