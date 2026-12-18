import SwiftUI

/// Sheet for creating a new custom folder or renaming an existing one.
struct FolderEditorView: View {
    enum Mode: Identifiable {
        case create(category: VaultCategory)
        case rename(folder: VaultFolder)

        var id: String {
            switch self {
            case .create(let category):
                return "create-\(category.rawValue)"
            case .rename(let folder):
                return "rename-\(folder.id.uuidString)"
            }
        }

        var navigationTitle: String {
            switch self {
            case .create:
                return "新建文件夹"
            case .rename:
                return "重命名文件夹"
            }
        }

        var fieldHeader: String {
            switch self {
            case .create(let category):
                return "在「\(category.title)」中新建文件夹"
            case .rename(let folder):
                return "重命名「\(folder.name)」"
            }
        }
    }

    let mode: Mode
    let repository: VaultRepository

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var errorMessage: String?
    @State private var isSaving = false
    @FocusState private var isNameFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("文件夹名称", text: $name)
                        .focused($isNameFocused)
                        .submitLabel(.done)
                        .onSubmit { submit() }
                        .disabled(isSaving)
                        .onChange(of: name) { _, newValue in
                            if newValue.count > 60 {
                                name = String(newValue.prefix(60))
                            }
                            errorMessage = nil
                        }
                } header: {
                    Text(mode.fieldHeader)
                } footer: {
                    Text("名称最多 60 个字符，不能包含 /、\\、: 或控制字符；同一分类中不能重名。")
                }

                if let errorMessage = errorMessage {
                    Section {
                        Label {
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundColor(AppTheme.danger)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(AppTheme.danger)
                        }
                    }
                }
            }
            .navigationTitle(mode.navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") {
                        submit()
                    }
                    .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                if case .rename(let folder) = mode {
                    name = folder.name
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    isNameFocused = true
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private func submit() {
        guard !isSaving else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "文件夹名称不能为空。"
            return
        }
        isSaving = true
        errorMessage = nil

        let completion: (Result<VaultFolder, Error>) -> Void = { result in
            isSaving = false
            switch result {
            case .success:
                dismiss()
            case .failure(let error):
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }

        switch mode {
        case .create(let category):
            repository.createFolder(name: trimmed, category: category, completion: completion)
        case .rename(let folder):
            repository.renameFolder(id: folder.id, newName: trimmed, completion: completion)
        }
    }
}

/// Identifies a move request for one or more selected items.
struct MoveItemRequest: Identifiable {
    let id = UUID()
    let itemIDs: [UUID]
    let category: VaultCategory
    /// Set when a single item is moved so its current folder can be marked as disabled.
    let currentFolderID: UUID?
}

/// Sheet listing all folders of the item's category. Choosing one moves every requested
/// item into it (sequentially, stopping and reporting the first failure).
struct MoveItemSheet: View {
    let request: MoveItemRequest
    let repository: VaultRepository
    /// Called once every requested item has been moved successfully.
    let onMoved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var isMoving = false
    @State private var errorMessage: String?

    private var destinationFolders: [VaultFolder] {
        let defaults = repository.folders.filter { $0.category == request.category && $0.isDefault }
        let custom = repository.folders
            .filter { $0.category == request.category && !$0.isDefault }
            .sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt < rhs.createdAt
                }
                return lhs.name.localizedCompare(rhs.name) == .orderedAscending
            }
        return defaults + custom
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if destinationFolders.isEmpty {
                        Text("当前分类没有可用的文件夹。")
                            .font(.footnote)
                            .foregroundColor(AppTheme.secondaryLabel)
                    }
                    ForEach(destinationFolders) { folder in
                        Button {
                            moveAll(to: folder)
                        } label: {
                            destinationRow(folder)
                        }
                        .buttonStyle(.plain)
                        .disabled(isMoving || isCurrentFolder(folder))
                    }
                } header: {
                    Text("将 \(request.itemIDs.count) 个项目移动到")
                } footer: {
                    Text("文件只能移动到同一分类下的文件夹。正在移动时请稍候。")
                }

                if let errorMessage = errorMessage {
                    Section {
                        Label {
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundColor(AppTheme.danger)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(AppTheme.danger)
                        }
                    }
                }
            }
            .navigationTitle("移动到文件夹")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isMoving)
                }
            }
            .overlay {
                if isMoving {
                    ZStack {
                        Color.black.opacity(0.35).ignoresSafeArea()
                        ProgressView("正在移动…")
                            .padding(20)
                            .background(AppTheme.secondaryBackground)
                            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(isMoving)
    }

    private func isCurrentFolder(_ folder: VaultFolder) -> Bool {
        guard let current = request.currentFolderID else { return false }
        return folder.id == current
    }

    private func destinationRow(_ folder: VaultFolder) -> some View {
        HStack(spacing: 12) {
            Image(systemName: folder.isDefault ? "tray.full.fill" : "folder.fill")
                .font(.system(size: 17, weight: .semibold))
                .foregroundColor(folder.isDefault ? AppTheme.accent : AppTheme.orange)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(folder.name)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppTheme.label)
                    .lineLimit(1)
                Text("\(repository.itemCount(inFolder: folder.id)) 个项目")
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.secondaryLabel)
            }
            Spacer(minLength: 6)
            if isCurrentFolder(folder) {
                Text("当前所在")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundColor(AppTheme.tertiaryLabel)
            } else if isMoving {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(AppTheme.tertiaryLabel)
            }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .opacity(isCurrentFolder(folder) ? 0.55 : 1.0)
    }

    private func moveAll(to folder: VaultFolder) {
        guard !isMoving else { return }
        let ids = request.itemIDs
        guard !ids.isEmpty else {
            dismiss()
            return
        }
        isMoving = true
        errorMessage = nil
        moveNext(ids: ids, index: 0, destination: folder)
    }

    private func moveNext(ids: [UUID], index: Int, destination: VaultFolder) {
        guard index < ids.count else {
            isMoving = false
            onMoved()
            dismiss()
            return
        }
        repository.moveItem(id: ids[index], toFolderID: destination.id) { result in
            switch result {
            case .success:
                moveNext(ids: ids, index: index + 1, destination: destination)
            case .failure(let error):
                isMoving = false
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}

/// Sheet for renaming a single active file. Omitting the extension keeps the original one.
struct ItemRenameView: View {
    let item: VaultItem
    let repository: VaultRepository

    @Environment(\.dismiss) private var dismiss
    @State private var name: String = ""
    @State private var errorMessage: String?
    @State private var isSaving = false
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("文件名称", text: $name)
                        .focused($isFocused)
                        .submitLabel(.done)
                        .onSubmit { submit() }
                        .disabled(isSaving)
                        .onChange(of: name) { _, newValue in
                            if newValue.count > 120 {
                                name = String(newValue.prefix(120))
                            }
                            errorMessage = nil
                        }
                } header: {
                    Text("重命名「\(item.displayName)」")
                } footer: {
                    Text("若省略扩展名，将自动保留原文件扩展名。名称最多 120 个字符。")
                }

                if let errorMessage = errorMessage {
                    Section {
                        Label {
                            Text(errorMessage)
                                .font(.footnote)
                                .foregroundColor(AppTheme.danger)
                        } icon: {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(AppTheme.danger)
                        }
                    }
                }
            }
            .navigationTitle("重命名文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                    .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSaving ? "保存中…" : "保存") {
                        submit()
                    }
                    .disabled(isSaving || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onAppear {
                let stem = (item.originalName as NSString).deletingPathExtension
                name = stem.isEmpty ? item.originalName : stem
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    isFocused = true
                }
            }
        }
        .presentationDetents([.medium])
        .presentationDragIndicator(.visible)
    }

    private func submit() {
        guard !isSaving else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "文件名不能为空。"
            return
        }
        isSaving = true
        errorMessage = nil
        repository.renameItem(id: item.id, newName: trimmed) { result in
            isSaving = false
            switch result {
            case .success:
                dismiss()
            case .failure(let error):
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
        }
    }
}
