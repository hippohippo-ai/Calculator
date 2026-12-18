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

    private static let compactDateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.dateFormat = "M月d日"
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

    static func compactDate(_ date: Date) -> String {
        compactDateFormatter.string(from: date)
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
        Button(action: onTap) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.shield.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.warning)
                Text("仍在使用默认密码 000000")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(AppTheme.label)
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text("修改")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppTheme.warning)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(AppTheme.warning.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("仍在使用默认密码 000000，点击修改")
    }
}

struct VaultEmptyStateView: View {
    let category: VaultCategory
    let isInsideFolder: Bool
    let onImportPhotos: () -> Void
    let onImportFiles: () -> Void
    let onCreateFolder: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: category.placeholderIcon)
                .font(.system(size: 24, weight: .regular))
                .foregroundColor(AppTheme.tertiaryLabel)
                .frame(width: 60, height: 60)
                .background(AppTheme.card)
                .clipShape(Circle())
            Text(isInsideFolder ? "空文件夹" : "暂无\(category.title)")
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(AppTheme.label)
            HStack(spacing: 8) {
                Menu {
                    Button(action: onImportPhotos) {
                        Label("从相册导入", systemImage: "photo.on.rectangle")
                    }
                    Button(action: onImportFiles) {
                        Label("从文件导入", systemImage: "doc.badge.plus")
                    }
                } label: {
                    Text("导入")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 8)
                        .background(AppTheme.accent)
                        .clipShape(Capsule())
                }

                if !isInsideFolder {
                    Button(action: onCreateFolder) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundColor(AppTheme.secondaryLabel)
                            .frame(width: 36, height: 36)
                            .background(AppTheme.card)
                            .clipShape(Circle())
                            .frame(width: 42, height: 42)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("新建文件夹")
                }
            }
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 36)
        .padding(.horizontal, 16)
    }
}

// MARK: - Small shared views

struct VaultSectionHeader: View {
    let title: String
    var count: Int?

    var body: some View {
        HStack(spacing: 5) {
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
            if let count = count {
                Text("\(count)")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(AppTheme.tertiaryLabel)
            }
            Spacer(minLength: 0)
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
