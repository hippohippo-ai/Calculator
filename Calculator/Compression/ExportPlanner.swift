import Foundation

/// Shared compression policy for exported archives.
enum ArchiveCompressionPolicy {
    /// Media and archive formats that are already compressed. They are stored without
    /// deflation; AES/7z encryption still applies to every file.
    static let incompressibleExtensions: Set<String> = [
        "jpg", "jpeg", "jpe", "heic", "heif", "png", "gif", "webp", "avif",
        "mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm",
        "mp3", "m4a", "aac", "flac", "zip", "7z", "rar", "gz"
    ]
}

/// Builds the archive tree for the current selection.
///
/// Layout:
/// - Loose items in the default folder → `Videos/<file>`, `Photos/<file>`, `Others/<file>`.
/// - Selected folders (whole folder) → `Videos/<Folder>/<file>`, including empty folders.
/// - Individually selected items inside a custom folder keep that folder level.
/// - Duplicate archive paths receive a ` (2)`, ` (3)` … suffix.
enum ExportPlanner {
    static let categoryOrder: [VaultCategory] = [.video, .photo, .other]

    static func makePlan(
        category: VaultCategory,
        items: [VaultItem],
        folders: [VaultFolder],
        selectedItemIDs: Set<UUID>,
        selectedFolderIDs: Set<UUID>
    ) -> ExportPlan {
        let categoryItems = items.filter { $0.category == category }
        let allCategoryFolders = folders.filter { $0.category == category && !$0.isDefault }
        let hiddenFolderID = folders.first(where: { $0.isDefault && $0.category == category })?.id

        // Use archive-safe folder names for every custom folder in this category so an
        // individually selected item inside an unselected folder keeps its folder level.
        var folderArchiveNames: [UUID: String] = [:]
        for folder in allCategoryFolders {
            folderArchiveNames[folder.id] = archiveComponent(folder.name, fallback: "文件夹")
        }

        let selectedFolders = allCategoryFolders.filter { selectedFolderIDs.contains($0.id) }
        let selectedFolderIDSet = Set(selectedFolders.map { $0.id })

        struct RawEntry {
            let rawPath: String
            let item: VaultItem
            let encryptedFileNameOverride: String?
        }

        var rawEntries: [RawEntry] = []
        let categoryPrefix = category.archiveFolderName

        /// Adds the item's displayed version (edited copy when present, otherwise the
        /// original) and, for an unedited Live photo, its silent companion clip.
        func appendItem(_ item: VaultItem, folderName: String?) {
            let directory = folderName.map { "\(categoryPrefix)/\($0)" } ?? categoryPrefix
            let fileName = archiveComponent(item.displayName, fallback: "文件")
            rawEntries.append(RawEntry(rawPath: "\(directory)/\(fileName)", item: item, encryptedFileNameOverride: nil))
            if let liveName = item.liveVideoFileName, !item.isEdited {
                let stem = (fileName as NSString).deletingPathExtension
                rawEntries.append(RawEntry(
                    rawPath: "\(directory)/\(stem)_Live.\(item.liveVideoExtension)",
                    item: item,
                    encryptedFileNameOverride: liveName
                ))
            }
        }

        // 1. Entire folders (include every item in the folder).
        for folder in selectedFolders.sorted(by: { $0.createdAt < $1.createdAt }) {
            let folderName = folderArchiveNames[folder.id] ?? "文件夹"
            let members = categoryItems
                .filter { $0.folderID == folder.id }
                .sorted { $0.createdAt < $1.createdAt }
            for item in members {
                appendItem(item, folderName: folderName)
            }
        }

        // 2. Individually selected items.
        for item in categoryItems.sorted(by: { $0.createdAt < $1.createdAt }) where selectedItemIDs.contains(item.id) {
            if selectedFolderIDSet.contains(item.folderID) {
                continue // Already included through its selected folder. Do not duplicate.
            }
            if item.folderID != hiddenFolderID, let folderName = folderArchiveNames[item.folderID] {
                appendItem(item, folderName: folderName)
            } else {
                appendItem(item, folderName: nil)
            }
        }

        var usedPaths = Set<String>()
        var files: [ExportFileEntry] = []
        for entry in rawEntries {
            let uniquePath = uniquifiedPath(entry.rawPath, used: &usedPaths)
            files.append(ExportFileEntry(
                item: entry.item,
                archivePath: uniquePath,
                encryptedFileNameOverride: entry.encryptedFileNameOverride
            ))
        }

        var emptyDirectories: [String] = []
        for folder in selectedFolders.sorted(by: { $0.createdAt < $1.createdAt }) {
            let hasMembers = categoryItems.contains(where: { $0.folderID == folder.id })
            if !hasMembers {
                let folderName = folderArchiveNames[folder.id] ?? "文件夹"
                emptyDirectories.append("\(categoryPrefix)/\(folderName)")
            }
        }

        return ExportPlan(files: files, emptyDirectories: emptyDirectories)
    }

    static func archiveTimestamp(for date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = .current
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        return formatter.string(from: date)
    }

    /// Sanitizes a single archive path component (never contains a slash).
    static func archiveComponent(_ raw: String, fallback: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? fallback : trimmed
        var cleaned = ""
        for scalar in candidate.unicodeScalars {
            let value = scalar.value
            let isForbidden = value == 47 || value == 92 || value == 58 || value == 42 || value == 63
                || value == 34 || value == 60 || value == 62 || value == 124
                || CharacterSet.controlCharacters.contains(scalar)
            if isForbidden {
                cleaned.append("_")
            } else {
                cleaned.unicodeScalars.append(scalar)
            }
        }
        var name = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        while name.hasPrefix(".") && name != "." && name != ".." && name.count > 1 {
            // Leading dots create hidden files in some extractors; keep the name visible.
            name.removeFirst()
        }
        if name.isEmpty || name == "." || name == ".." {
            name = fallback
        }
        let nsName = name as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension
        let maximumLength = 120
        if name.count > maximumLength {
            let keep = max(1, maximumLength - (ext.isEmpty ? 0 : ext.count + 1))
            name = ext.isEmpty ? String(stem.prefix(keep)) : "\(String(stem.prefix(keep))).\(ext)"
        }
        return name
    }

    private static func uniquifiedPath(_ rawPath: String, used: inout Set<String>) -> String {
        if used.insert(rawPath.lowercased()).inserted {
            return rawPath
        }
        let nsPath = rawPath as NSString
        let directory = nsPath.deletingLastPathComponent
        let fileName = nsPath.lastPathComponent as NSString
        let ext = fileName.pathExtension
        let stem = fileName.deletingPathExtension
        var index = 2
        while true {
            let candidateName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidate = directory.isEmpty ? candidateName : "\(directory)/\(candidateName)"
            if used.insert(candidate.lowercased()).inserted {
                return candidate
            }
            index += 1
        }
    }
}
