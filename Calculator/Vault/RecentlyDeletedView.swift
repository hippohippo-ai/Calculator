import SwiftUI

/// Sheet for Recently Deleted. Deleted items stay encrypted in the vault for 30 days and
/// can be restored to their original folder (or the category's default folder when the
/// original folder no longer exists).
struct RecentlyDeletedView: View {
    @EnvironmentObject private var repository: VaultRepository
    @Environment(\.dismiss) private var dismiss

    @State private var dialog: TrashDialog?
    @State private var workingItemIDs: Set<UUID> = []
    @State private var isEmptying = false

    private var trashedItems: [VaultItem] { repository.trashedItems }

    var body: some View {
        NavigationStack {
            ZStack {
                AppTheme.background
                    .ignoresSafeArea()

                if trashedItems.isEmpty {
                    emptyState
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            infoBanner
                            ForEach(trashedItems) { item in
                                trashRow(item)
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.top, 10)
                        .padding(.bottom, 24)
                    }
                }
            }
            .navigationTitle("最近删除")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("清空") {
                        dialog = .confirmEmpty(count: trashedItems.count)
                    }
                    .disabled(trashedItems.isEmpty || isEmptying)
                    .foregroundColor(trashedItems.isEmpty || isEmptying ? AppTheme.tertiaryLabel : AppTheme.danger)
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .onAppear {
            repository.purgeExpiredTrash { result in
                if case .failure(let error) = result {
                    dialog = .error(errorMessage(error))
                }
            }
        }
        .alert(item: $dialog) { dialog in
            makeAlert(for: dialog)
        }
    }

    // MARK: - Subviews

    private var infoBanner: some View {
        HStack(alignment: .top, spacing: 9) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .padding(.top, 1)
            Text("删除的文件会在“最近删除”中继续加密保留 \(VaultRepository.trashRetentionDays) 天，期间可恢复到原文件夹；原文件夹已不存在时恢复到默认文件夹。到期后自动永久删除，也可手动清空。")
                .font(.system(size: 12))
                .foregroundColor(AppTheme.secondaryLabel)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(12)
        .background(AppTheme.accent.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(AppTheme.accent.opacity(0.22), lineWidth: 0.6)
        )
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(AppTheme.secondaryLabel.opacity(0.12))
                    .frame(width: 78, height: 78)
                Image(systemName: "trash")
                    .font(.system(size: 30, weight: .medium))
                    .foregroundColor(AppTheme.secondaryLabel)
            }
            Text("最近删除是空的")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(AppTheme.label)
            Text("删除的照片、视频和其他文件会保留在这里 \(VaultRepository.trashRetentionDays) 天，期间可以恢复。")
                .font(.system(size: 13))
                .foregroundColor(AppTheme.secondaryLabel)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 28)
            Button("完成") {
                dismiss()
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundColor(AppTheme.accent)
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(AppTheme.accent.opacity(0.14))
            .clipShape(Capsule())
            .buttonStyle(.plain)
            .padding(.top, 2)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 60)
    }

    private func trashRow(_ item: VaultItem) -> some View {
        let isBusy = workingItemIDs.contains(item.id)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                VaultThumbnailView(item: item, repository: repository, cornerRadius: 10)
                    .frame(width: 56, height: 56)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.displayName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(AppTheme.label)
                        .lineLimit(2)
                        .truncationMode(.middle)
                    Text(metaLine(for: item))
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .lineLimit(1)
                    Text(retentionLine(for: item))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(AppTheme.orange)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 8) {
                Button {
                    restore(item)
                } label: {
                    Label("恢复", systemImage: "arrow.uturn.backward")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(AppTheme.accent)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBusy || isEmptying)
                .accessibilityLabel("恢复 \(item.displayName)")

                Button {
                    dialog = .confirmPermanentDelete(id: item.id, name: item.displayName)
                } label: {
                    Label("永久删除", systemImage: "trash")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(AppTheme.danger)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(AppTheme.danger.opacity(0.14))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
                .disabled(isBusy || isEmptying)
                .accessibilityLabel("永久删除 \(item.displayName)")

                Spacer(minLength: 0)
            }
            .opacity(isBusy ? 0.55 : 1)
        }
        .padding(12)
        .background(AppTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(AppTheme.separator.opacity(0.35), lineWidth: 0.5)
        )
    }

    // MARK: - Formatting

    private func metaLine(for item: VaultItem) -> String {
        var parts: [String] = [kindTitle(for: item), VaultFormat.fileSize(item.fileSize)]
        if item.mediaKind == .photo && item.isEdited {
            parts.append("已编辑")
        }
        if item.mediaKind == .photo && item.isLivePhoto {
            parts.append("实况")
        }
        if let lensTag = item.lensTag, !lensTag.isEmpty {
            parts.append(lensTag)
        }
        return parts.joined(separator: " · ")
    }

    private func kindTitle(for item: VaultItem) -> String {
        switch item.mediaKind {
        case .photo: return "照片"
        case .video: return "视频"
        case .document: return "其他文件"
        }
    }

    private func retentionLine(for item: VaultItem) -> String {
        guard let deletedAt = item.deletedAt else { return "可恢复" }
        guard let expiration = VaultRepository.trashExpirationDate(for: item) else {
            return "删除于 \(VaultFormat.shortDate(deletedAt))"
        }
        let seconds = expiration.timeIntervalSinceNow
        if seconds <= 0 {
            return "已到期 · 将自动永久删除"
        }
        let remainingDays = max(1, Int((seconds / 86_400).rounded(.up)))
        return "删除于 \(VaultFormat.shortDate(deletedAt)) · 剩余 \(remainingDays) 天"
    }

    // MARK: - Actions

    private func restore(_ item: VaultItem) {
        guard !workingItemIDs.contains(item.id) else { return }
        workingItemIDs.insert(item.id)
        repository.restoreItems(ids: Set([item.id])) { result in
            _ = workingItemIDs.remove(item.id)
            if case .failure(let error) = result {
                dialog = .error(errorMessage(error))
            }
        }
    }

    private func permanentlyDelete(id: UUID) {
        guard !workingItemIDs.contains(id) else { return }
        workingItemIDs.insert(id)
        repository.permanentlyDeleteTrashItems(ids: Set([id])) { result in
            _ = workingItemIDs.remove(id)
            if case .failure(let error) = result {
                dialog = .error(errorMessage(error))
            }
        }
    }

    private func emptyTrash() {
        guard !isEmptying else { return }
        isEmptying = true
        repository.emptyTrash { result in
            isEmptying = false
            if case .failure(let error) = result {
                dialog = .error(errorMessage(error))
            }
        }
    }

    private func errorMessage(_ error: Error) -> String {
        (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
    }

    // MARK: - Alerts

    private func makeAlert(for dialog: TrashDialog) -> Alert {
        switch dialog {
        case .confirmPermanentDelete(let id, let name):
            return Alert(
                title: Text("永久删除"),
                message: Text("将永久删除「\(name)」。此操作无法撤销。"),
                primaryButton: .destructive(Text("永久删除")) {
                    permanentlyDelete(id: id)
                },
                secondaryButton: .cancel(Text("取消"))
            )
        case .confirmEmpty(let count):
            return Alert(
                title: Text("清空最近删除"),
                message: Text("将永久删除“最近删除”中的 \(count) 个文件。此操作无法撤销。"),
                primaryButton: .destructive(Text("清空")) {
                    emptyTrash()
                },
                secondaryButton: .cancel(Text("取消"))
            )
        case .error(let message):
            return Alert(
                title: Text("操作失败"),
                message: Text(message),
                dismissButton: .default(Text("好"))
            )
        }
    }
}

private enum TrashDialog: Identifiable {
    case confirmPermanentDelete(id: UUID, name: String)
    case confirmEmpty(count: Int)
    case error(String)

    var id: String {
        switch self {
        case .confirmPermanentDelete(let id, _):
            return "delete-\(id.uuidString)"
        case .confirmEmpty(let count):
            return "empty-\(count)"
        case .error(let message):
            return "error-\(message)"
        }
    }
}
