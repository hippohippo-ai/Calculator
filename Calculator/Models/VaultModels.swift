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
    /// Random UUID file name (with `.vltthumb` suffix) inside `.VaultData/thumbnails/`.
    var thumbnailFileName: String?
    var folderID: UUID
    let fileSize: Int64
    let createdAt: Date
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
        pixelHeight: Int? = nil
    ) {
        self.id = id
        self.originalName = originalName
        self.category = category
        self.mediaKind = mediaKind
        self.encryptedFileName = encryptedFileName
        self.thumbnailFileName = thumbnailFileName
        self.folderID = folderID
        self.fileSize = fileSize
        self.createdAt = createdAt
        self.source = source
        self.lensTag = lensTag
        self.durationSeconds = durationSeconds
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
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
}

struct DocumentImportSummary {
    let importedItems: [VaultItem]
    let failedCount: Int
    let importedOriginalURLs: [URL]
}
