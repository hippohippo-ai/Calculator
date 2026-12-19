import SwiftUI

/// Wrapper so an `ExportPlan` can drive `.sheet(item:)`.
struct PendingExport: Identifiable {
    let id = UUID()
    let plan: ExportPlan
}

/// Export parameters captured by the sheet. The gallery starts the export only after the
/// sheet has fully dismissed, so the share sheet can never race with a dismissing sheet.
/// `password == nil` means a plain, unencrypted ZIP export.
struct ExportStartRequest {
    let plan: ExportPlan
    let format: ArchiveFormat
    let password: String?
    let stripMetadata: Bool
}

/// Two-step export panel.
/// Step 1 chooses the export option (plain unencrypted ZIP or encrypted archive).
/// Step 2 holds only the settings that belong to the chosen option.
struct ExportSheetView: View {
    let pending: PendingExport
    let onConfirm: (ArchiveFormat, String?, Bool) -> Void

    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var format: ArchiveFormat = .zip
    @State private var useCustomPassword = false
    @State private var customPassword = ""
    @State private var confirmPassword = ""
    @State private var stripMetadata = true
    @State private var defaultPasswordLength: Int?
    /// Non-nil while the user must confirm exporting files whose metadata cannot be stripped.
    @State private var pendingWarningMode: ExportSecurityMode?
    @State private var errorMessage: String?
    @State private var didLoadDefaults = false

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

    /// Number of planned files whose metadata cannot be stripped automatically.
    private var unstrippedMetadataFileCount: Int {
        plan.files.reduce(into: 0) { count, entry in
            guard entry.item.mediaKind != .document else { return }
            let ext = (entry.archivePath as NSString).pathExtension.lowercased()
            let isVideoEntry = entry.encryptedFileNameOverride != nil || entry.item.mediaKind == .video
            if isVideoEntry {
                if !VideoMetadataSanitizer.supportedExtensions.contains(ext) { count += 1 }
            } else if entry.item.mediaKind == .photo {
                if !ExifSanitizer.supportedExtensions.contains(ext) { count += 1 }
            }
        }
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
                    ForEach(ExportSecurityMode.allCases) { mode in
                        NavigationLink(value: mode) {
                            modeRow(mode)
                        }
                    }
                } header: {
                    Text("导出选项")
                } footer: {
                    Text("先选择导出方式，再在下一步设置该方式的具体参数。")
                }
            }
            .navigationTitle("导出")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        dismiss()
                    }
                }
            }
            .navigationDestination(for: ExportSecurityMode.self) { mode in
                settingsForm(for: mode)
            }
            .onAppear {
                errorMessage = nil
                guard !didLoadDefaults else { return }
                didLoadDefaults = true
                defaultPasswordLength = appModel.currentExportPassword()?.count
                stripMetadata = appModel.settings.stripMetadataOnExport
                if defaultPasswordLength == nil {
                    useCustomPassword = true
                }
            }
        }
        .alert("部分文件无法清除元数据", isPresented: Binding(
            get: { pendingWarningMode != nil },
            set: { if !$0 { pendingWarningMode = nil } }
        )) {
            Button("继续导出") {
                confirmWarningExport()
            }
            Button("取消", role: .cancel) {
                pendingWarningMode = nil
            }
        } message: {
            Text("有 \(unstrippedMetadataFileCount) 个文件不支持自动清除元数据，导出后将保留原始 GPS、设备或拍摄时间信息。")
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    // MARK: - Step 2: settings for the chosen option

    @ViewBuilder
    private func settingsForm(for mode: ExportSecurityMode) -> some View {
        Form {
            if mode == .plain {
                plainInfoSection
                metadataSection
            } else {
                formatSection
                metadataSection
                passwordSection
            }
            errorSection
        }
        .navigationTitle(mode == .plain ? "普通导出设置" : "加密导出设置")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Drop errors raised on the other step so they never leak across steps.
            errorMessage = nil
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("开始导出") {
                    startExport(mode: mode)
                }
            }
        }
    }

    private var plainInfoSection: some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "doc.zipper")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                    .frame(width: 30)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 4) {
                    Text("普通 ZIP（.zip）")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(AppTheme.label)
                    Text("不加密、不设置密码，任何设备都能直接解压；压缩包内的文件名与内容都未加密。")
                        .font(.system(size: 12))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 4)
        } header: {
            Text("普通导出（不加密）")
        } footer: {
            Text("如导出内容包含隐私照片，建议返回上一步改用“加密导出”。")
        }
    }

    private var formatSection: some View {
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
    }

    private var metadataSection: some View {
        Section {
            Toggle(isOn: $stripMetadata) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("清除照片与视频的 GPS 和拍摄信息")
                        .font(.system(size: 14, weight: .medium))
                    Text("处理 JPG / HEIC / PNG / TIFF 与 MOV / MP4 / M4V 视频；GIF / WebP / DNG 等保持原样。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                }
            }
            .tint(AppTheme.accent)
            if stripMetadata, unstrippedMetadataFileCount > 0 {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(AppTheme.warning)
                        .padding(.top, 1)
                    Text("所选内容中有 \(unstrippedMetadataFileCount) 个文件（如 DNG / WebP / AVIF / GIF，或 MKV / AVI 等视频）无法自动清除元数据，导出后将保留原始 GPS、设备或拍摄时间信息。")
                        .font(.footnote)
                        .foregroundColor(AppTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("隐私元数据")
        } footer: {
            Text("开启后会重新编码导出的照片并重新封装导出视频，移除照片 EXIF / IPTC 与视频（含实况照片配对短片，支持 MOV / MP4 / M4V）中的 GPS、设备型号、拍摄时间等元数据，同时保留照片方向。")
        }
    }

    private var passwordSection: some View {
        Section {
            Picker("导出密码来源", selection: $useCustomPassword.animation()) {
                Text("使用设置中的默认导出密码").tag(false)
                Text("本次使用一次性密码").tag(true)
            }
            .pickerStyle(.inline)
            .labelsHidden()

            if useCustomPassword {
                SecureField("一次性导出密码（4–128 位，英文、数字、符号）", text: $customPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: customPassword) { _, _ in errorMessage = nil }
                SecureField("再次输入一次性导出密码", text: $confirmPassword)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .onChange(of: confirmPassword) { _, _ in errorMessage = nil }
            } else if let length = defaultPasswordLength {
                HStack(spacing: 10) {
                    Image(systemName: "key.fill")
                        .foregroundColor(AppTheme.success)
                    Text("将使用设置中的默认导出密码（\(length) 位）。")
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
                    Text("无法读取设置中的默认导出密码（尚未设置，或含有不支持的字符）。请改用“本次使用一次性密码”，或前往“设置 → 修改导出密码”重新设置（只需验证图库解锁密码）。")
                        .font(.footnote)
                        .foregroundColor(AppTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        } header: {
            Text("加密密码")
        } footer: {
            Text("默认导出密码保存在系统钥匙串中，只能包含英文字母、数字和英文符号，避免部分解压工具无法识别中文、全角字符或空格。一次性密码只用于本次导出，不会被保存，也不会修改默认导出密码。")
        }
    }

    @ViewBuilder
    private var errorSection: some View {
        if let errorMessage = errorMessage {
            Section {
                Label {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundColor(AppTheme.danger)
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(AppTheme.danger)
                }
            }
        }
    }

    // MARK: - Rows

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

    private func modeRow(_ mode: ExportSecurityMode) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: mode.systemImage)
                .font(.system(size: 20, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .frame(width: 30)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 4) {
                Text(mode.title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundColor(AppTheme.label)
                Text(mode.subtitle)
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 6)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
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

    // MARK: - Export

    private func startExport(mode: ExportSecurityMode) {
        guard let request = preparedRequest(for: mode) else { return }
        if request.stripMetadata && unstrippedMetadataFileCount > 0 {
            pendingWarningMode = mode
            return
        }
        onConfirm(request.format, request.password, request.stripMetadata)
        dismiss()
    }

    private func confirmWarningExport() {
        guard let mode = pendingWarningMode else { return }
        pendingWarningMode = nil
        guard let request = preparedRequest(for: mode) else { return }
        onConfirm(request.format, request.password, request.stripMetadata)
        dismiss()
    }

    private func preparedRequest(for mode: ExportSecurityMode) -> (format: ArchiveFormat, password: String?, stripMetadata: Bool)? {
        errorMessage = nil
        guard !plan.isEmpty else {
            errorMessage = "所选内容为空，无法导出。"
            return nil
        }

        switch mode {
        case .plain:
            return (.zip, nil, stripMetadata)
        case .encrypted:
            let password: String
            if useCustomPassword {
                guard PasswordPolicy.isValidExportPassword(customPassword) else {
                    errorMessage = "一次性导出密码必须为 \(PasswordPolicy.exportPasswordRuleText)。"
                    return nil
                }
                guard customPassword == confirmPassword else {
                    errorMessage = "两次输入的一次性导出密码不一致。"
                    return nil
                }
                password = customPassword
            } else {
                // Read the stored default fresh at export time so the archive is always
                // encrypted with the password that is currently saved in Settings.
                guard let stored = appModel.currentExportPassword() else {
                    errorMessage = "无法读取设置中的默认导出密码（尚未设置，或含有不支持的字符）。请改用一次性密码，或前往“设置 → 修改导出密码”重新设置。"
                    return nil
                }
                password = stored
            }
            return (format, password, stripMetadata)
        }
    }
}
