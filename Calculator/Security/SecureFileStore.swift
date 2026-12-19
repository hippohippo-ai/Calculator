import Foundation

enum SecureFileStoreError: LocalizedError {
    case ioFailure(String)
    case protectionFailure(String)
    case backupExclusionFailure(String)

    var errorDescription: String? {
        switch self {
        case .ioFailure(let name):
            return "无法写入受保护文件：\(name)"
        case .protectionFailure(let name):
            return "无法设置文件保护等级：\(name)"
        case .backupExclusionFailure(let name):
            return "无法将文件标记为不参与备份：\(name)"
        }
    }
}

/// Every directory and file inside `.VaultData` must carry
/// `FileProtectionType.complete`. These helpers are the only place that creates
/// vault files, so the policy cannot be forgotten by callers.
enum SecureFileStore {
    static let completeProtection: FileProtectionType = .complete

    static func setCompleteProtection(at url: URL) throws {
        do {
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: url.path
            )
        } catch {
            throw SecureFileStoreError.protectionFailure(url.lastPathComponent)
        }
    }

    /// Marks a directory or file as excluded from iCloud and Finder/iTunes backups.
    /// A directory's exclusion applies to every item inside it.
    static func excludeFromBackup(at url: URL) throws {
        var mutableURL = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        do {
            try mutableURL.setResourceValues(values)
        } catch {
            throw SecureFileStoreError.backupExclusionFailure(url.lastPathComponent)
        }
    }

    static func createDirectory(at url: URL) throws {
        let fm = FileManager.default
        var isDirectory: ObjCBool = false
        if !fm.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            try fm.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.complete]
            )
        }
        if fm.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue {
            try setCompleteProtection(at: url)
        }
    }

    static func createProtectedEmptyFile(at url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        let created = fm.createFile(
            atPath: url.path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.complete]
        )
        guard created else {
            throw SecureFileStoreError.ioFailure(url.lastPathComponent)
        }
        try setCompleteProtection(at: url)
    }

    static func writeProtected(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        try createProtectedEmptyFile(at: url)
        do {
            let handle = try FileHandle(forWritingTo: url)
            do {
                try handle.write(contentsOf: data)
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }
        } catch {
            try? fm.removeItem(at: url)
            throw error
        }
        try setCompleteProtection(at: url)
    }

    /// Atomic replacement for small protected files such as the encrypted index.
    static func writeAtomicallyProtected(_ data: Data, to url: URL) throws {
        let fm = FileManager.default
        let directory = url.deletingLastPathComponent()
        let temporaryURL = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        do {
            try writeProtected(data, to: temporaryURL)
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: temporaryURL)
            } else {
                try fm.moveItem(at: temporaryURL, to: url)
            }
            try setCompleteProtection(at: url)
        } catch {
            try? fm.removeItem(at: temporaryURL)
            throw error
        }
    }

    static func copyProtected(from source: URL, to destination: URL) throws {
        let fm = FileManager.default
        try createProtectedEmptyFile(at: destination)
        do {
            let input = try FileHandle(forReadingFrom: source)
            defer { try? input.close() }
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            while let chunk = try input.read(upToCount: 1024 * 1024), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
            }
        } catch {
            try? fm.removeItem(at: destination)
            throw error
        }
        try setCompleteProtection(at: destination)
    }

    static func removeIfExists(at url: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    /// Recursively re-applies `.complete` to an existing tree. Used after unlocking,
    /// when protected files first become readable, and during vault preparation.
    static func hardenTree(at root: URL) {
        let fm = FileManager.default
        try? setCompleteProtection(at: root)
        guard let enumerator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { _, _ in true }
        ) else { return }
        for case let url as URL in enumerator {
            try? setCompleteProtection(at: url)
        }
    }

    static func removeContents(of directory: URL) {
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: []
        ) else { return }
        for child in children {
            try? fm.removeItem(at: child)
        }
    }
}
