import SwiftUI

/// Settings hub: independent gallery/export password management, discreet camera settings
/// and storage/privacy information.
struct SettingsView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var settings: SettingsStore
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if appModel.isDefaultGalleryPassword || appModel.isDefaultExportPassword {
                    Section {
                        if appModel.isDefaultGalleryPassword {
                            defaultPasswordWarning(
                                title: "图库解锁密码仍为默认值 0000",
                                detail: "任何人输入 0000 并按 = 即可进入图库，请立即修改。"
                            )
                        }
                        if appModel.isDefaultExportPassword {
                            defaultPasswordWarning(
                                title: "导出密码仍为默认值 0000",
                                detail: "导出的压缩包会使用该密码加密，建议改为独立的强密码。"
                            )
                        }
                    } header: {
                        Text("安全提醒")
                    }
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
                                ? "当前为默认密码 0000 · 4–12 位纯数字"
                                : "用于在计算器输入密码并按 = 解锁 · 4–12 位纯数字"
                        )
                    }

                    NavigationLink {
                        ChangePasswordView(kind: .export)
                    } label: {
                        settingsRow(
                            icon: "key.fill",
                            color: AppTheme.orange,
                            title: "修改导出密码",
                            subtitle: appModel.isDefaultExportPassword
                                ? "当前为默认密码 0000 · 独立于图库解锁密码"
                                : "仅用于加密 .zip / .7z 导出 · 4–128 位"
                        )
                    }
                } header: {
                    Text("双密码管理")
                } footer: {
                    Text("两套密码完全独立并分别保存在系统钥匙串（Keychain）中：图库密码只负责解锁，导出密码只负责加密压缩包，修改任意一个都不会影响另一个。")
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
                    Text("在图库主界面（分类根目录）向左滑动进入纯黑相机：点击屏幕或按音量下键拍照，长按屏幕录像、松手停止；向右滑动或双指双击退出并自动保存。拍照全程静音，无闪光灯与手电筒。")
                }

                Section {
                    infoRow(icon: "folder.fill", title: "加密存储位置", value: "Library/Application Support/.VaultData/")
                    infoRow(icon: "checkmark.shield.fill", title: "文件保护等级", value: "FileProtectionType.complete")
                    infoRow(icon: "lock.shield.fill", title: "文件与缩略图加密", value: "AES-GCM（CryptoKit）")
                    infoRow(icon: "photo.on.rectangle.angled", title: "系统相册", value: "绝不自动写入")
                } header: {
                    Text("存储与隐私")
                } footer: {
                    Text("所有拍摄与导入的文件、缩略图及索引均以密文保存于应用沙盒，不出现在“文件”App 或“照片”App 中；照片的原图、编辑后的版本与实况短片全部加密保存。导出时解密的临时文件与压缩包会在分享面板关闭后立即清除。")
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
        }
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
            photoText = "Pro RAW（无损 TIFF）"
        } else if settings.livePhotoEnabled {
            photoText = "Live + \(settings.photoFormat.title)"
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
