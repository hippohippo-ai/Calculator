import SwiftUI

/// Wrapper so an `ExportPlan` can drive `.sheet(item:)`.
struct PendingExport: Identifiable {
    let id = UUID()
    let plan: ExportPlan
}

/// Export parameters captured by the sheet. The gallery starts the export only after the
/// sheet has fully dismissed, so the share sheet can never race with a dismissing sheet.
struct ExportStartRequest {
    let plan: ExportPlan
    let format: ArchiveFormat
    let password: String
    let stripMetadata: Bool
}

/// Export configuration panel: format (AES-256 ZIP or LZMA2 + encrypted-header 7z) and
/// password (stored export password by default, or a temporary custom password).
struct ExportSheetView: View {
    let pending: PendingExport
    let onConfirm: (ArchiveFormat, String, Bool) -> Void

    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var format: ArchiveFormat = .zip
    @State private var useCustomPassword = false
    @State private var customPassword = ""
    @State private var confirmPassword = ""
    @State private var stripMetadata = true
    @State private var defaultPassword: String?
    @State private var errorMessage: String?

    private var plan: ExportPlan { pending.plan }

    private var archiveRootFolders: [String] {
        var roots = Set<String>()
        for file in plan.files {
            if let first = file.archivePath.split(separator: "/").first {
                roots.insert(String(first))
            }
        }
        for directory in plan.emptyDirectories {
            if let first = directory.split(separator: "/").first {
                roots.insert(String(first))
            }
        }
        return roots.sorted()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    summaryRow(title: "文件", value: "\(plan.files.count) 个", systemImage: "doc.on.doc.fill")
                    if !plan.emptyDirectories.isEmpty {
                        summaryRow(
                            title: "空文件夹",
                            value: "\(plan.emptyDirectories.count) 个",
                            systemImage: "folder.fill"
                        )
                    }
                    if !archiveRootFolders.isEmpty {
                        summaryRow(
                            title: "压缩包内目录",
                            value: archiveRootFolders.joined(separator: "、"),
                            systemImage: "square.stack.3d.up.fill"
                        )
                    }
                } header: {
                    Text("导出内容")
                } footer: {
                    Text("所选文件夹会保留层级结构；重名文件会自动追加“ (2)”等序号。")
                }

                Section {
                    ForEach(ArchiveFormat.allCases) { candidate in
                        Button {
                            format = candidate
                            errorMessage = nil
                        } label: {
                            formatRow(candidate)
                        }
                        .buttonStyle(.plain)
                    }
                } header: {
                    Text("压缩与加密格式")
                } footer: {
                    Text(format.subtitle)
                }

                Section {
                    Toggle(isOn: $stripMetadata) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("清除照片 GPS 与拍摄信息（EXIF）")
                                .font(.system(size: 14, weight: .medium))
                            Text("仅处理 JPG / HEIC / PNG / TIFF；DNG 原片保持原样。")
                                .font(.system(size: 11))
                                .foregroundColor(AppTheme.secondaryLabel)
                        }
                    }
                    .tint(AppTheme.accent)
                } header: {
                    Text("隐私元数据")
                } footer: {
                    Text("开启后会重新编码导出的照片并移除 GPS、设备型号、拍摄时间等 EXIF / IPTC 信息，同时保留画面方向。")
                }

                Section {
                    Picker("导出密码来源", selection: $useCustomPassword.animation()) {
                        Text("使用设置中的导出密码").tag(false)
                        Text("本次使用自定义密码").tag(true)
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()

                    if useCustomPassword {
                        SecureField("自定义导出密码（4–128 位）", text: $customPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: customPassword) { _, _ in errorMessage = nil }
                        SecureField("再次输入自定义导出密码", text: $confirmPassword)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .onChange(of: confirmPassword) { _, _ in errorMessage = nil }
                    } else if let stored = defaultPassword {
                        HStack(spacing: 10) {
                            Image(systemName: "key.fill")
                                .foregroundColor(AppTheme.success)
                            Text("将使用设置中的导出密码（\(stored.count) 位）。")
                                .font(.footnote)
                                .foregroundColor(AppTheme.secondaryLabel)
                        }
                        if appModel.isDefaultExportPassword {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(AppTheme.warning)
                                    .padding(.top, 1)
                                Text("导出密码仍为初始默认值 0000，建议导出后在设置中修改。")
                                    .font(.footnote)
                                    .foregroundColor(AppTheme.warning)
                            }
                        }
                    } else {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(AppTheme.warning)
                                .padding(.top, 1)
                            Text("无法读取设置中的导出密码，请改用“本次使用自定义密码”，或稍后在设置中重新设置导出密码。")
                                .font(.footnote)
                                .foregroundColor(AppTheme.warning)
                        }
                    }
                } header: {
                    Text("加密密码")
                } footer: {
                    Text("导出密码独立于图库解锁密码。选择“本次自定义密码”不会修改设置中的导出密码，也不会被保存。")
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
            .navigationTitle("加密导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("开始导出") {
                        startExport()
                    }
                }
            }
            .onAppear {
                defaultPassword = appModel.currentExportPassword()
                stripMetadata = appModel.settings.stripMetadataOnExport
                if defaultPassword == nil {
                    useCustomPassword = true
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private func summaryRow(title: String, value: String, systemImage: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: systemImage)
                .font(.system(size: 15, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .frame(width: 24)
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(AppTheme.secondaryLabel)
            Spacer(minLength: 10)
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppTheme.label)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }

    private func formatRow(_ candidate: ArchiveFormat) -> some View {
        let selected = candidate == format
        return HStack(alignment: .top, spacing: 12) {
            Image(systemName: candidate.systemImage)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(selected ? AppTheme.accent : AppTheme.secondaryLabel)
                .frame(width: 30)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(candidate.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(AppTheme.label)
                Text(candidate.subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundColor(selected ? AppTheme.accent : AppTheme.tertiaryLabel)
                .padding(.top, 1)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func startExport() {
        errorMessage = nil
        guard !plan.isEmpty else {
            errorMessage = "所选内容为空，无法导出。"
            return
        }

        let password: String
        if useCustomPassword {
            guard PasswordPolicy.isValidExportPassword(customPassword) else {
                errorMessage = "自定义导出密码长度必须为 4–128 位，且不能包含换行或控制字符。"
                return
            }
            guard customPassword == confirmPassword else {
                errorMessage = "两次输入的自定义导出密码不一致。"
                return
            }
            password = customPassword
        } else {
            guard let stored = defaultPassword ?? appModel.currentExportPassword() else {
                errorMessage = "无法读取设置中的导出密码，请改用自定义密码。"
                return
            }
            password = stored
        }

        onConfirm(format, password, stripMetadata)
        dismiss()
    }
}
