import SwiftUI

/// High-level export choice shown on the first step of the export panel.
enum ExportSecurityMode: String, CaseIterable, Identifiable {
    case plain
    case encrypted

    var id: String { rawValue }

    var title: String {
        switch self {
        case .plain: return "普通导出（不加密）"
        case .encrypted: return "加密导出"
        }
    }

    var subtitle: String {
        switch self {
        case .plain: return "直接打包为普通 ZIP，不设置密码，任何设备都能直接解压。"
        case .encrypted: return "使用密码加密压缩包，解压时需要输入密码。"
        }
    }

    var systemImage: String {
        switch self {
        case .plain: return "doc.zipper"
        case .encrypted: return "lock.doc.fill"
        }
    }
}

enum ArchiveFormat: String, CaseIterable, Identifiable {
    case zip
    case sevenZip

    var id: String { rawValue }

    var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .sevenZip: return "7z"
        }
    }

    var title: String {
        switch self {
        case .zip: return "ZIP（AES-256 加密）"
        case .sevenZip: return "7z（LZMA2 + 加密文件头）"
        }
    }

    var subtitle: String {
        switch self {
        case .zip: return "兼容性最好；文件名可见，内容使用 AES-256 加密。"
        case .sevenZip: return "内容使用 LZMA2 压缩并加密；文件头同时加密，不输入密码连文件名与目录结构也无法查看。"
        }
    }

    var systemImage: String {
        switch self {
        case .zip: return "doc.zipper"
        case .sevenZip: return "shippingbox.fill"
        }
    }
}

struct ExportProgressInfo: Equatable {
    let fraction: Double
    let message: String
    /// True for an unencrypted plain ZIP export (drives the overlay title and icon).
    var isPlain: Bool = false
}

struct ImportProgressInfo: Equatable {
    let fraction: Double?
    let message: String
}

/// One decrypted file that must be written into the staging tree at `archivePath`.
struct ExportFileEntry {
    let item: VaultItem
    let archivePath: String
    /// When set, export this encrypted blob instead of the item's displayed version
    /// (used for the silent Live companion clip).
    let encryptedFileNameOverride: String?

    init(item: VaultItem, archivePath: String, encryptedFileNameOverride: String? = nil) {
        self.item = item
        self.archivePath = archivePath
        self.encryptedFileNameOverride = encryptedFileNameOverride
    }
}

struct ExportPlan {
    let files: [ExportFileEntry]
    let emptyDirectories: [String]

    var isEmpty: Bool { files.isEmpty && emptyDirectories.isEmpty }
}

/// Result handed to the system share sheet. `sessionDirectory` owns both the archive
/// and every temporary decrypted artifact and is erased as soon as sharing ends.
struct ExportShareRequest: Identifiable {
    let id: UUID
    let url: URL
    let sessionDirectory: URL
    let format: ArchiveFormat

    init(id: UUID = UUID(), url: URL, sessionDirectory: URL, format: ArchiveFormat) {
        self.id = id
        self.url = url
        self.sessionDirectory = sessionDirectory
        self.format = format
    }
}

/// Lightweight app-level alert that stays independent from SwiftUI presentation races.
struct AppAlert: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let primaryTitle: String?
    let primaryAction: (() -> Void)?
    let secondaryTitle: String?
    let isDestructive: Bool
    /// Seconds to keep the alert on screen before it closes by itself.
    /// `nil` leaves the alert open until the user taps a button.
    let autoDismissDelay: TimeInterval?

    init(
        title: String,
        message: String,
        primaryTitle: String? = "好",
        primaryAction: (() -> Void)? = nil,
        secondaryTitle: String? = nil,
        isDestructive: Bool = false,
        autoDismissDelay: TimeInterval? = nil
    ) {
        self.title = title
        self.message = message
        self.primaryTitle = primaryTitle
        self.primaryAction = primaryAction
        self.secondaryTitle = secondaryTitle
        self.isDestructive = isDestructive
        self.autoDismissDelay = autoDismissDelay
    }

    var swiftUIAlert: Alert {
        let titleText = Text(title)
        let messageText = Text(message)
        let primaryLabel = primaryTitle ?? "好"
        let primaryButton: Alert.Button = isDestructive
            ? .destructive(Text(primaryLabel), action: primaryAction)
            : .default(Text(primaryLabel), action: primaryAction)

        if let secondaryTitle = secondaryTitle {
            return Alert(
                title: titleText,
                message: messageText,
                primaryButton: primaryButton,
                secondaryButton: .cancel(Text(secondaryTitle))
            )
        }
        return Alert(title: titleText, message: messageText, dismissButton: primaryButton)
    }
}
