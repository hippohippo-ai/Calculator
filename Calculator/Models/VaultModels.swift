import Foundation

enum VaultCategory: String, CaseIterable, Codable, Identifiable, Hashable {
    case video
    case photo
    case other

    var id: String { rawValue }

    var title: String {
        switch self {
        case .video: return "视频"
        case .photo: return "图片"
        case .other: return "其他"
        }
    }

    var englishTitle: String {
        switch self {
        case .video: return "Videos"
        case .photo: return "Photos"
        case .other: return "Others"
        }
    }

    /// Directory name used inside exported archives.
    var archiveFolderName: String { englishTitle }

    var systemImage: String {
        switch self {
        case .video: return "video.fill"
        case .photo: return "photo.fill"
        case .other: return "doc.fill"
        }
    }

    var placeholderIcon: String {
        switch self {
        case .video: return "video"
        case .photo: return "photo"
        case .other: return "doc.text"
        }
    }
}

enum VaultMediaKind: String, Codable, Hashable {
    case photo
    case video
    case document

    var category: VaultCategory {
        switch self {
        case .photo: return .photo
        case .video: return .video
        case .document: return .other
        }
    }
}

enum VaultItemSource: String, Codable, Hashable {
    case camera
    case photoLibrary
    case fileImport
}

struct VaultFolder: Identifiable, Codable, Hashable {
    let id: UUID
    var name: String
    let category: VaultCategory
    let isDefault: Bool
    let createdAt: Date

    init(id: UUID = UUID(), name: String, category: VaultCategory, isDefault: Bool, createdAt: Date = Date()) {
        self.id = id
        self.name = name
        self.category = category
        self.isDefault = isDefault
        self.createdAt = createdAt
    }
}

struct VaultItem: Identifiable, Codable, Hashable {
    let id: UUID
    var originalName: String
    let category: VaultCategory
    let mediaKind: VaultMediaKind
    /// Random UUID file name (with `.vlt` suffix) inside `.VaultData/files/`.
    let encryptedFileName: String
    /// Optional encrypted edited copy (`.vlt`) of a photo. The original blob is never modified.
    var editedFileName: String?
    /// File extension of the edited copy (e.g. `jpg` or `tiff`).
    var editedFileExtension: String?
    /// Optional encrypted Live companion clip (`.vlt`) captured with the photo.
    var liveVideoFileName: String?
    /// Container extension of the Live companion: `mov` for a real system Live Photo,
    /// `mp4` for the legacy silent companion clip. Nil on old indexes defaults to `mp4`.
    /// Both containers are played directly with `AVPlayer` in the viewer.
    var liveVideoFileExtension: String?
    /// Random UUID file name (with `.vltthumb` suffix) inside `.VaultData/thumbnails/`.
    var thumbnailFileName: String?
    var folderID: UUID
    /// Size of the currently displayed blob (edited copy when present).
    var fileSize: Int64
    let createdAt: Date
    /// Set when the item is moved to Recently Deleted; nil while it is in the gallery.
    var deletedAt: Date?
    let source: VaultItemSource
    var lensTag: String?
    let durationSeconds: Double?
    let pixelWidth: Int?
    let pixelHeight: Int?

    init(
        id: UUID = UUID(),
        originalName: String,
        category: VaultCategory,
        mediaKind: VaultMediaKind,
        encryptedFileName: String,
        thumbnailFileName: String? = nil,
        folderID: UUID,
        fileSize: Int64,
        createdAt: Date = Date(),
        source: VaultItemSource,
        lensTag: String? = nil,
        durationSeconds: Double? = nil,
        pixelWidth: Int? = nil,
        pixelHeight: Int? = nil,
        editedFileName: String? = nil,
        editedFileExtension: String? = nil,
        liveVideoFileName: String? = nil,
        liveVideoFileExtension: String? = nil,
        deletedAt: Date? = nil
    ) {
        self.id = id
        self.originalName = originalName
        self.category = category
        self.mediaKind = mediaKind
        self.encryptedFileName = encryptedFileName
        self.editedFileName = editedFileName
        self.editedFileExtension = editedFileExtension
        self.liveVideoFileName = liveVideoFileName
        self.liveVideoFileExtension = liveVideoFileExtension
        self.thumbnailFileName = thumbnailFileName
        self.folderID = folderID
        self.fileSize = fileSize
        self.createdAt = createdAt
        self.deletedAt = deletedAt
        self.source = source
        self.lensTag = lensTag
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
    }

    /// Blob that represents the version currently shown to the user: the edited copy
    /// when one exists, otherwise the untouched original.
    var displayedFileName: String { editedFileName ?? encryptedFileName }

    var isEdited: Bool { editedFileName != nil }

    var isLivePhoto: Bool { liveVideoFileName != nil }

    /// Stores the encrypted Live companion clip that belongs to this photo.
    mutating func attachLiveClip(fileName: String, fileExtension: String) {
        liveVideoFileName = fileName
        liveVideoFileExtension = fileExtension
    }

    /// Extension to use for the companion clip inside exported archives.
    var liveVideoExtension: String {
        let raw = (liveVideoFileExtension ?? "mp4").lowercased()
        return raw.isEmpty ? "mp4" : raw
    }

    var isTrashed: Bool { deletedAt != nil }

    /// Name shown in the UI and used inside exported archives. Edited photos use the
    /// extension of the edited copy so exported bytes always match the file name.
    var displayName: String {
        guard editedFileName != nil, let ext = editedFileExtension, !ext.isEmpty else {
            return originalName
        }
        let nsName = originalName as NSString
        let stem = nsName.deletingPathExtension
        return stem.isEmpty ? "\(nsName).\(ext)" : "\(stem).\(ext)"
    }
}

struct VaultIndex: Codable {
    var version: Int = 1
    var folders: [VaultFolder] = []
    var items: [VaultItem] = []
}

enum VaultDisplayMode: String, CaseIterable {
    case grid
    case list
}

enum VaultSortOrder: String, CaseIterable, Identifiable {
    case newestFirst
    case oldestFirst
    case nameAscending
    case nameDescending
    case largestFirst

    var id: String { rawValue }

    var title: String {
        switch self {
        case .newestFirst: return "最新添加"
        case .oldestFirst: return "最早添加"
        case .nameAscending: return "名称 A → Z"
        case .nameDescending: return "名称 Z → A"
        case .largestFirst: return "文件最大"
        }
    }

    var systemImage: String {
        switch self {
        case .newestFirst: return "arrow.down"
        case .oldestFirst: return "arrow.up"
        case .nameAscending: return "textformat.abc"
        case .nameDescending: return "textformat.abc"
        case .largestFirst: return "externaldrive"
        }
    }
}

/// Decrypted temporary document prepared for Quick Look.
struct PreparedDocumentPreview: Identifiable {
    let id = UUID()
    let url: URL
    let title: String
}

/// Asks the vault screen to jump to a category root after an import.
struct CategoryFocusRequest: Equatable {
    let id = UUID()
    var category: VaultCategory
}

struct PhotoImportSummary {
    let importedItems: [VaultItem]
    let failedCount: Int
    let assetIdentifiers: [String]
    /// Number of Live Photos whose still image imported but whose paired movie could not
    /// be encrypted. Their asset identifiers are deliberately left out of
    /// `assetIdentifiers` so the originals are kept.
    let partialLiveFailureCount: Int

    init(
        importedItems: [VaultItem],
        failedCount: Int,
        assetIdentifiers: [String],
        partialLiveFailureCount: Int = 0
    ) {
        self.importedItems = importedItems
        self.failedCount = failedCount
        self.assetIdentifiers = assetIdentifiers
        self.partialLiveFailureCount = partialLiveFailureCount
    }
}
