import Foundation

/// Selects the primary vault or the independent decoy/guest vault.
enum VaultProfile: String, Equatable {
    case primary
    case decoy

    var rootDirectoryName: String {
        switch self {
        case .primary: return ".VaultData"
        case .decoy: return ".VaultDataDecoy"
        }
    }

    var envelopeAccount: String {
        switch self {
        case .primary: return "vault.gallery.envelope.v1"
        case .decoy: return "vault.decoy.envelope.v1"
        }
    }

    /// Keychain item holding this vault profile's own export password. The decoy vault
    /// must never read or overwrite the primary vault's export password.
    var exportPasswordAccount: String {
        switch self {
        case .primary: return "vault.export.password.v1"
        case .decoy: return "vault.decoy.export.password.v1"
        }
    }
}

/// All persistent and transient vault data lives under
/// `Library/Application Support/.VaultData/` (or `.VaultDataDecoy/`) — never in `Documents/`.
struct VaultPaths {
    let profile: VaultProfile
    let root: URL
    let filesDirectory: URL
    let thumbnailsDirectory: URL
    let cameraWorkDirectory: URL
    let stagingDirectory: URL
    let exportTempDirectory: URL
    let viewerTempDirectory: URL
    let indexFile: URL

    init(profile: VaultProfile = .primary, fileManager: FileManager = .default) {
        self.profile = profile
        let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let rootURL = base.appendingPathComponent(profile.rootDirectoryName, isDirectory: true)
        self.root = rootURL
        self.filesDirectory = rootURL.appendingPathComponent("files", isDirectory: true)
        self.thumbnailsDirectory = rootURL.appendingPathComponent("thumbnails", isDirectory: true)
        self.cameraWorkDirectory = rootURL.appendingPathComponent("work", isDirectory: true)
            .appendingPathComponent("camera", isDirectory: true)
        self.stagingDirectory = rootURL.appendingPathComponent("work", isDirectory: true)
            .appendingPathComponent("staging", isDirectory: true)
        self.exportTempDirectory = rootURL.appendingPathComponent("tmp", isDirectory: true)
            .appendingPathComponent("export", isDirectory: true)
        self.viewerTempDirectory = rootURL.appendingPathComponent("tmp", isDirectory: true)
            .appendingPathComponent("viewer", isDirectory: true)
        self.indexFile = rootURL.appendingPathComponent("index.vault")
    }

    /// Creates every directory with `.complete` protection and hardens any existing files.
    /// Only truly transient directories are cleared here; `.work/camera` is kept so raw
    /// camera files from an interrupted background transition can be recovered on next unlock.
    func prepare() throws {
        try SecureFileStore.createDirectory(at: root)
        // Keep the whole vault tree (including plaintext camera/export work files left by an
        // interrupted background transition) out of iCloud and Finder/iTunes backups.
        try SecureFileStore.excludeFromBackup(at: root)
        try SecureFileStore.createDirectory(at: filesDirectory)
        try SecureFileStore.createDirectory(at: thumbnailsDirectory)
        try SecureFileStore.createDirectory(at: cameraWorkDirectory)
        try SecureFileStore.createDirectory(at: stagingDirectory)
        try SecureFileStore.createDirectory(at: exportTempDirectory)
        try SecureFileStore.createDirectory(at: viewerTempDirectory)
        SecureFileStore.removeContents(of: viewerTempDirectory)
        SecureFileStore.hardenTree(at: root)
    }

    func cleanTransientDirectories() {
        SecureFileStore.removeContents(of: stagingDirectory)
        SecureFileStore.removeContents(of: viewerTempDirectory)
    }

    static func isInside(_ candidate: URL, directory: URL) -> Bool {
        let directoryPath = directory.standardizedFileURL.path
        let prefix = directoryPath.hasSuffix("/") ? directoryPath : directoryPath + "/"
        return candidate.standardizedFileURL.path.hasPrefix(prefix)
    }
}
