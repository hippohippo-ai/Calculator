import SwiftUI

/// Settings hub: independent gallery/export password management, discreet camera settings
/// and storage/privacy information.
struct SettingsView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss
    @State private var faceIDStatus: FaceIDSupportStatus = FaceIDAuthenticator.supportStatus()
    @State private var isConfirmingFaceID = false
    @State private var faceIDError: String?

    var body: some View {
        NavigationStack {
            List {
                if appModel.isDefaultGalleryPassword || appModel.isDefaultExportPassword || appModel.isLegacyGalleryPassword || appModel.isStoredExportPasswordUnsupported() {
                    Section {
                        if appModel.isDefaultGalleryPassword {
                            defaultPasswordWarning(
                                title: "图库解锁密码仍为默认值 000000",
                                detail: "任何人输入 000000 并长按 = 即可进入图库，请立即修改。"
                            )
                        }
                        if appModel.isLegacyGalleryPassword {
                            defaultPasswordWarning(
                                title: "图库解锁密码仍为旧版格式",
                                detail: "当前使用旧版 4–12 位纯数字密码，仍可正常解锁。请前往“修改图库解锁密码”，将密码改为新的 6 位数字或运算符（+ − × ÷）组合。"
                            )
                        }
                        if appModel.isDefaultExportPassword {
                            defaultPasswordWarning(
                                title: "导出密码仍为默认值 0000",
                                detail: "加密导出的压缩包会使用该密码，建议在“修改导出密码”中改为独立的强密码（需验证图库解锁密码）。"
                            )
                        }
                        if appModel.isStoredExportPasswordUnsupported() {
                            defaultPasswordWarning(
                                title: "默认导出密码含有不支持的字符",
                                detail: "当前保存的默认导出密码包含空格、中文或全角字符等，部分解压工具可能无法识别，无法用于加密导出。请前往“修改导出密码”重新设置（只需验证图库解锁密码）。"
                            )
                        }
                    } header: {
                        Text("安全提醒")
                    }
                }

                Section {
                    Toggle(isOn: faceIDBinding) {
                        HStack(spacing: 12) {
                            IconBadge(systemName: "faceid", color: AppTheme.accent, size: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("使用 Face ID")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(AppTheme.label)
                                Text(faceIDDetailText)
                                    .font(.system(size: 11))
                                    .foregroundColor(AppTheme.secondaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .tint(AppTheme.accent)
                    .disabled(!faceIDStatus.isAvailable || isConfirmingFaceID)

                    if let faceIDError = faceIDError {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(AppTheme.danger)
                                .padding(.top, 1)
                            Text(faceIDError)
                                .font(.system(size: 12))
                                .foregroundColor(AppTheme.danger)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                } header: {
                    Text("面容 ID 解锁")
                } footer: {
                    Text(faceIDFooter)
                }

                Section {
                    Toggle(isOn: $settings.terminateOnLock) {
                        HStack(spacing: 12) {
                            IconBadge(systemName: "power", color: AppTheme.danger, size: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("锁屏或切后台保存后彻底退出")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(AppTheme.label)
                                Text("开启后，在锁屏或离开应用时会自动保存进行中的拍摄、加密落盘并锁定图库，随后终止应用进程，下次打开为全新冷启动")
                                    .font(.system(size: 11))
                                    .foregroundColor(AppTheme.secondaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .tint(AppTheme.accent)
                } header: {
                    Text("后台锁定")
                } footer: {
                    Text("仅在停止录像、加密入库、刷新索引并释放密钥全部完成后才退出；未完成保存的原始拍摄会保留在受保护目录，并在下次解锁时自动恢复。仅建议用于个人自签或企业分发，App Store 版本请保持关闭。")
                }

                Section {
                    NavigationLink {
                        ChangePasswordView(kind: .gallery)
                    } label: {
                        settingsRow(
                            icon: "lock.fill",
                            color: AppTheme.accent,
                            title: "修改图库解锁密码",
                            subtitle: appModel.isDefaultGalleryPassword
                                ? "当前为默认密码 000000 · 6 位数字或运算符"
                                : "用于在计算器输入后长按 = 解锁 · 6 位数字或 + − × ÷"
                        )
                    }

                    NavigationLink {
                        ChangePasswordView(kind: .export)
                    } label: {
                        settingsRow(
                            icon: "key.fill",
                            color: AppTheme.orange,
                            title: "修改导出密码",
                            subtitle: exportPasswordSubtitle
                        )
                    }
                } header: {
                    Text("双密码管理")
                } footer: {
                    Text("两套密码分别保存在系统钥匙串（Keychain）中：图库解锁密码为 6 位数字或运算符（+ − × ÷）组合，只负责解锁；导出密码只负责加密压缩包（4–128 位英文字母、数字和英文符号）。修改导出密码时验证的是当前图库解锁密码，而不是原导出密码；修改任意一个都不会影响另一个。")
                }

                Section {
                    NavigationLink {
                        CameraSettingsView()
                    } label: {
                        settingsRow(
                            icon: "camera.fill",
                            color: AppTheme.success,
                            title: "隐蔽相机与画质",
                            subtitle: cameraSummary
                        )
                    }
                } header: {
                    Text("隐蔽相机")
                } footer: {
                    Text("在计算器界面从屏幕左侧向右滑动进入纯黑相机：点击屏幕或按音量下键拍照，长按屏幕录像、松手停止；相机内横向滑动或双指双击退出并自动保存、回到计算器。相机打开时屏幕亮度强制降到最低并锁定，不受系统自动亮度等影响，退出后恢复。图库主界面向右滑动可锁定并返回计算器。拍照全程静音，无闪光灯与手电筒。")
                }

                Section {
                    NavigationLink {
                        DecoyPasswordView()
                    } label: {
                        settingsRow(
                            icon: "theatermasks.fill",
                            color: AppTheme.orange,
                            title: "诱饵图库与伪装密码",
                            subtitle: decoyConfiguredForDisplay
                                ? "已开启 · 使用另一套密码进入独立空间"
                                : "未开启 · 可设置第二套密码进入独立图库"
                        )
                    }
                } header: {
                    Text("诱饵图库")
                } footer: {
                    Text("设置第二套 6 位密码后，在计算器输入该密码并长按 = 会进入独立的诱饵图库；主图库与诱饵图库的文件、索引和主密钥完全隔离。主图库与诱饵图库的设置页面和入口完全一致。")
                }

                Section {
                    Toggle(isOn: $settings.stripMetadataOnExport) {
                        HStack(spacing: 12) {
                            IconBadge(systemName: "eye.slash.fill", color: AppTheme.accent, size: 30)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("导出时清除照片与视频的 GPS 和元数据")
                                    .font(.system(size: 15, weight: .medium))
                                    .foregroundColor(AppTheme.label)
                                Text("处理 JPG / HEIC / PNG / TIFF 与 MOV / MP4 / M4V 视频；GIF / WebP / DNG 等保持原样")
                                    .font(.system(size: 11))
                                    .foregroundColor(AppTheme.secondaryLabel)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .tint(AppTheme.accent)
                } header: {
                    Text("导出隐私")
                } footer: {
                    Text("开启后，每次导出默认剥离照片中的 GPS 经纬度、设备型号、拍摄时间等 EXIF / IPTC 元数据，并移除普通视频（MOV / MP4 / M4V）与实况照片配对短片中的 GPS 和设备信息，同时保留照片方向。仍可在导出面板中为单次导出关闭。")
                }

                Section {
                    infoRow(icon: "folder.fill", title: "加密存储位置", value: "Library/Application Support/.VaultData/")
                    infoRow(icon: "checkmark.shield.fill", title: "文件保护等级", value: "FileProtectionType.complete")
                    infoRow(icon: "lock.shield.fill", title: "文件与缩略图加密", value: "AES-GCM（CryptoKit）")
                    infoRow(icon: "photo.on.rectangle.angled", title: "系统相册", value: "绝不自动写入")
                } header: {
                    Text("存储与隐私")
                } footer: {
                    Text("所有拍摄与导入的文件、缩略图及索引均以密文保存于应用沙盒，不出现在“文件”App 或“照片”App 中；照片的原图、编辑后的版本与实况内容全部加密保存。导出时解密的临时文件与压缩包会在分享面板关闭后立即清除。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                faceIDStatus = FaceIDAuthenticator.supportStatus()
            }
        }
    }

    /// Shows the configured status only for the vault the user is actually in: inside the
    /// decoy vault the row must look identical to a primary vault without a decoy.
    private var decoyConfiguredForDisplay: Bool {
        appModel.hasDecoyVaultConfigured && !appModel.isDecoySession
    }

    // MARK: - Face ID

    private var faceIDBinding: Binding<Bool> {
        Binding(
            get: { settings.faceIDEnabled },
            set: { newValue in
                guard !isConfirmingFaceID else { return }
                if newValue {
                    let status = FaceIDAuthenticator.supportStatus()
                    faceIDStatus = status
                    guard status.isAvailable else { return }
                    faceIDError = nil
                    isConfirmingFaceID = true
                    appModel.confirmFaceIDForEnabling { success in
                        isConfirmingFaceID = false
                        if success {
                            settings.faceIDEnabled = true
                        } else {
                            faceIDError = "Face ID 验证未通过，未开启。请重试。"
                        }
                    }
                } else {
                    faceIDError = nil
                    settings.faceIDEnabled = false
                }
            }
        )
    }

    private var faceIDDetailText: String {
        if isConfirmingFaceID {
            return "正在验证面容 ID…"
        }
        if !faceIDStatus.isAvailable {
            return faceIDStatus.message
        }
        if settings.faceIDEnabled {
            return "已开启：输入解锁密码并长按 = 后，还需通过面容 ID 验证"
        }
        return "已关闭：输入解锁密码并长按 = 后，直接进入隐藏图库"
    }

    private var faceIDFooter: String {
        if !faceIDStatus.isAvailable {
            return "开启后可选择使用 Face ID：每次输入正确的图库解锁密码后，还需通过面容 ID 验证才能进入隐藏图库。只有硬件支持 Face ID 且已录入面容的设备才能开启；开启前会先进行一次面容 ID 验证。"
        }
        return "开启后，在计算器输入正确解锁密码并长按 = 后，还需通过 Face ID 验证才会进入隐藏图库；关闭时输入密码后直接进入。开启前会先验证一次面容 ID。如果之后在系统设置中移除或停用面容 ID，将自动关闭此选项并使用密码直接解锁；面容 ID 暂时锁定期间需先用设备密码解锁设备。"
    }

    private var exportPasswordSubtitle: String {
        if appModel.isStoredExportPasswordUnsupported() {
            return "当前密码含不支持的字符 · 请重新设置"
        }
        return appModel.isDefaultExportPassword
            ? "当前为默认密码 0000 · 修改时验证图库解锁密码"
            : "仅用于加密 .zip / .7z 导出 · 修改时验证图库解锁密码"
    }

    private var cameraSummary: String {
        let names = settings.selectedLenses.map { $0.displayName }.joined(separator: " + ")
        let lensText: String
        if names.isEmpty {
            lensText = "未选择镜头"
        } else if settings.selectedLenses.count == 2 {
            lensText = "\(names)（双摄）"
        } else {
            lensText = "\(names)（单摄）"
        }
        let codec = settings.videoCodec == .hevc ? "HEVC" : "H.264"
        let audio = settings.recordAudio ? "开" : "关"
        let photoText: String
        if settings.proRAWEnabled {
            photoText = "Apple Pro RAW（DNG / TIFF 回退）"
        } else if settings.livePhotoEnabled {
            photoText = "Live（系统实况 / 静音短片回退）+ \(settings.photoFormat.title)"
        } else {
            photoText = settings.photoFormat.title
        }
        return "\(lensText) · \(settings.videoResolution.shortTitle) \(codec) · 照片 \(photoText) · 录音\(audio)"
    }

    private func settingsRow(icon: String, color: Color, title: String, subtitle: String) -> some View {
        HStack(spacing: 12) {
            IconBadge(systemName: icon, color: color, size: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(AppTheme.label)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    private func defaultPasswordWarning(title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(AppTheme.warning)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.warning)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func infoRow(icon: String, title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppTheme.secondaryLabel)
                .frame(width: 22)
                .padding(.top, 1)
            Text(title)
                .font(.system(size: 14))
                .foregroundColor(AppTheme.label)
            Spacer(minLength: 8)
            Text(value)
                .font(.system(size: 11, weight: .medium))
                .foregroundColor(AppTheme.secondaryLabel)
                .multilineTextAlignment(.trailing)
        }
    }
}
