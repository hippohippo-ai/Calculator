import SwiftUI
import UIKit

// MARK: - Formatting

enum VaultFormat {
    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.isAdaptive = true
        formatter.includesUnit = true
        return formatter
    }()

    private static let fullDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "yyyy年M月d日 HH:mm"
        return formatter
    }()

    private static let shortDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter
    }()

    static func fileSize(_ bytes: Int64) -> String {
        byteFormatter.string(fromByteCount: max(bytes, 0))
    }

    static func fullDate(_ date: Date) -> String {
        fullDateFormatter.string(from: date)
    }

    static func shortDate(_ date: Date) -> String {
        shortDateFormatter.string(from: date)
    }

    static func duration(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return nil }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - File icons

enum FileKindIcon {
    static func symbolName(for item: VaultItem) -> String {
        switch item.mediaKind {
        case .photo:
            return "photo"
        case .video:
            return "video.fill"
        case .document:
            return symbolName(fileExtension: (item.originalName as NSString).pathExtension)
        }
    }

    static func symbolName(fileExtension ext: String) -> String {
        switch ext.lowercased() {
        case "pdf":
            return "doc.richtext"
        case "txt", "md", "rtf", "log", "csv":
            return "doc.text"
        case "doc", "docx", "pages":
            return "doc.text.fill"
        case "xls", "xlsx", "numbers":
            return "tablecells"
        case "ppt", "pptx", "key":
            return "rectangle.on.rectangle"
        case "zip", "rar", "7z", "tar", "gz":
            return "archivebox"
        case "mp3", "wav", "m4a", "aac", "flac":
            return "waveform"
        default:
            return "doc"
        }
    }

    static func extensionLabel(for item: VaultItem) -> String {
        let ext = (item.originalName as NSString).pathExtension.uppercased()
        return ext.isEmpty ? "FILE" : ext
    }
}

// MARK: - Thumbnail

/// Loads and displays an encrypted thumbnail. Photos and videos without a thumbnail fall
/// back to a neutral placeholder with a media icon. Document items show an icon tile.
struct VaultThumbnailView: View {
    let item: VaultItem
    let repository: VaultRepository
    var cornerRadius: CGFloat = 12

    @State private var image: UIImage?

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                placeholder
                if item.mediaKind != .document, let image = image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: "\(item.id.uuidString)-\(item.thumbnailFileName ?? "none")") {
            guard item.mediaKind != .document else { return }
            let loaded = await repository.loadThumbnailAsync(for: item)
            guard !Task.isCancelled else { return }
            image = loaded
        }
    }

    private var placeholder: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.16, green: 0.19, blue: 0.27),
                    Color(red: 0.09, green: 0.10, blue: 0.15)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            VStack(spacing: 4) {
                Image(systemName: FileKindIcon.symbolName(for: item))
                    .font(.system(size: item.mediaKind == .document ? 24 : 22, weight: .regular))
                    .foregroundColor(.white.opacity(0.62))
                if item.mediaKind == .document {
                    Text(FileKindIcon.extensionLabel(for: item))
                        .font(.system(size: 9, weight: .semibold, design: .rounded))
                        .foregroundColor(.white.opacity(0.5))
                        .lineLimit(1)
                }
            }
            .padding(4)
        }
    }
}

// MARK: - Selection

struct SelectionCircle: View {
    let isSelected: Bool
    var size: CGFloat = 24

    var body: some View {
        ZStack {
            Circle()
                .fill(isSelected ? AppTheme.accent : Color.black.opacity(0.38))
            Circle()
                .strokeBorder(isSelected ? AppTheme.accent : Color.white.opacity(0.85), lineWidth: 1.6)
            if isSelected {
                Image(systemName: "checkmark")
                    .font(.system(size: size * 0.48, weight: .bold))
                    .foregroundColor(.white)
            }
        }
        .frame(width: size, height: size)
    }
}

// MARK: - Banner & empty state

struct DefaultPasswordBanner: View {
    let onTap: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.shield.fill")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(AppTheme.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text("仍在使用默认密码 000000")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.label)
                Text("任何人输入 000000 并按 = 即可进入图库。请尽快在设置中修改图库解锁密码（可混合数字与运算符）。")
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Button(action: onTap) {
                Text("去修改")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppTheme.warning)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(AppTheme.warning.opacity(0.16))
                    .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
        .padding(12)
        .background(AppTheme.warning.opacity(0.10))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AppTheme.warning.opacity(0.35), lineWidth: 0.8)
        )
    }
}

struct VaultEmptyStateView: View {
    let category: VaultCategory
    let isInsideFolder: Bool
    let onImportPhotos: () -> Void
    let onImportFiles: () -> Void
    let onCreateFolder: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(AppTheme.accent.opacity(0.12))
                    .frame(width: 78, height: 78)
                Image(systemName: category.placeholderIcon)
                    .font(.system(size: 30, weight: .medium))
                    .foregroundColor(AppTheme.accent)
            }
            Text(isInsideFolder ? "这个文件夹还是空的" : "还没有\(category.title)")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(AppTheme.label)
            Text("可从系统相册或“文件”导入，所有内容都会加密保存在本机图库中。")
                .font(.system(size: 13))
                .foregroundColor(AppTheme.secondaryLabel)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 12)
            HStack(spacing: 10) {
                Button(action: onImportPhotos) {
                    Label("从相册导入", systemImage: "photo.on.rectangle")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(AppTheme.accent)
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)

                Button(action: onImportFiles) {
                    Label("从文件导入", systemImage: "doc.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(AppTheme.accent.opacity(0.15))
                        .foregroundColor(AppTheme.accent)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
            .padding(.top, 2)

            if !isInsideFolder {
                Button(action: onCreateFolder) {
                    Label("新建文件夹", systemImage: "folder.badge.plus")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(AppTheme.elevated)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 34)
        .padding(.horizontal, 16)
    }
}

// MARK: - Small shared views

struct VaultSectionHeader: View {
    let title: String
    var count: Int?
    var trailingText: String?

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
            if let count = count {
                Text("\(count)")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppTheme.tertiaryLabel)
            }
            Spacer(minLength: 8)
            if let trailingText = trailingText {
                Text(trailingText)
                    .font(.system(size: 11))
                    .foregroundColor(AppTheme.tertiaryLabel)
            }
        }
        .padding(.horizontal, 2)
    }
}

/// Media badge shown at the bottom-leading corner of grid thumbnails.
struct MediaKindBadge: View {
    let item: VaultItem

    var body: some View {
        if item.mediaKind == .video {
            badge(icon: "play.fill", text: item.durationSeconds.flatMap { VaultFormat.duration($0) }, monospaced: true)
        } else if item.mediaKind == .photo, item.isEdited {
            badge(icon: "crop.rotate", text: "已编辑", monospaced: false)
        } else if item.mediaKind == .photo, item.isLivePhoto {
            badge(icon: "livephoto", text: "LIVE", monospaced: false)
        }
    }

    private func badge(icon: String, text: String?, monospaced: Bool) -> some View {
        HStack(spacing: 3) {
            Image(systemName: icon)
                .font(.system(size: 8, weight: .bold))
            if let text = text {
                Text(text)
                    .font(.system(size: 10, weight: .semibold, design: monospaced ? .monospaced : .default))
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .background(Color.black.opacity(0.55))
        .clipShape(Capsule())
        .padding(6)
    }
}
