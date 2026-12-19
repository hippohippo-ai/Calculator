import SwiftUI

/// Camera and media settings: lens selection with hardware multi-cam compatibility,
/// video resolution/codec, photo format/quality and blind-operation feedback toggles.
struct CameraSettingsView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var settings: SettingsStore

    private var hardware: CameraHardwareService { appModel.hardware }
    private var availableLenses: [CameraLens] { hardware.availableLenses }
    private var selectedLenses: [CameraLens] { settings.selectedLenses }
    private var isDualSelected: Bool { selectedLenses.count >= 2 }
    private var singleSelectedLens: CameraLens? { selectedLenses.count == 1 ? selectedLenses.first : nil }

    var body: some View {
        Form {
            lensSection
            videoSection
            photoSection
            behaviorSection
            notesSection
        }
        .navigationTitle("隐蔽相机与画质")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: - Lenses

    private var lensSection: some View {
        Section {
            if availableLenses.isEmpty {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: "camera.badge.ellipsis")
                        .foregroundColor(AppTheme.warning)
                        .padding(.top, 1)
                    Text("当前设备没有检测到可用相机镜头（模拟器不支持相机采集）。请使用真机查看可用镜头。")
                        .font(.system(size: 12))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            ForEach(CameraLens.allCases) { lens in
                let state = lensState(for: lens)
                Button {
                    toggleLens(lens)
                } label: {
                    lensRow(lens, state: state)
                }
                .buttonStyle(.plain)
                .disabled(!state.canToggle)
            }
        } header: {
            Text("镜头选择（最多同时 2 个）")
        } footer: {
            Text(lensSectionFooter)
        }
    }

    private enum LensRowState {
        case selected(canDeselect: Bool)
        case selectable
        case incompatible(conflictsWith: CameraLens)
        case limitReached
        case unsupported(reason: String)

        var isSelected: Bool {
            if case .selected = self { return true }
            return false
        }

        var canToggle: Bool {
            switch self {
            case .selected(let canDeselect):
                return canDeselect
            case .selectable:
                return true
            case .incompatible, .limitReached, .unsupported:
                return false
            }
        }

        var annotation: String? {
            switch self {
            case .selected(let canDeselect):
                return canDeselect ? nil : "至少保留 1 个镜头"
            case .selectable:
                return nil
            case .incompatible(let other):
                return "与「\(other.displayName)」硬件不兼容"
            case .limitReached:
                return "已达 2 个镜头上限"
            case .unsupported(let reason):
                return reason
            }
        }

        var showsWarning: Bool {
            switch self {
            case .incompatible, .unsupported:
                return true
            default:
                return false
            }
        }
    }

    private func lensState(for lens: CameraLens) -> LensRowState {
        guard availableLenses.contains(lens) else {
            return .unsupported(reason: "本机不可用")
        }
        if selectedLenses.contains(lens) {
            return .selected(canDeselect: selectedLenses.count > 1)
        }
        if let single = singleSelectedLens {
            if hardware.isCompatible(single, lens) {
                return .selectable
            }
            return .incompatible(conflictsWith: single)
        }
        if selectedLenses.count >= 2 {
            return .limitReached
        }
        return .selectable
    }

    private func lensRow(_ lens: CameraLens, state: LensRowState) -> some View {
        let enabled = state.isSelected || state.canToggle
        let iconColor: Color = state.isSelected
            ? AppTheme.accent
            : (enabled ? AppTheme.label : AppTheme.tertiaryLabel)
        return HStack(spacing: 12) {
            Image(systemName: lens.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundColor(iconColor)
                .frame(width: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(lens.displayName)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundColor(enabled ? AppTheme.label : AppTheme.tertiaryLabel)
                if let annotation = state.annotation {
                    Text(annotation)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(state.showsWarning ? AppTheme.warning : AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 6)
            Image(systemName: state.isSelected ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 20))
                .foregroundColor(state.isSelected ? AppTheme.accent : AppTheme.tertiaryLabel)
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .opacity(enabled ? 1.0 : 0.55)
    }

    private func toggleLens(_ lens: CameraLens) {
        guard availableLenses.contains(lens) else { return }
        var current = selectedLenses
        if let index = current.firstIndex(of: lens) {
            guard current.count > 1 else { return }
            current.remove(at: index)
        } else {
            guard current.count < 2 else { return }
            if let first = current.first, !hardware.isCompatible(first, lens) { return }
            current.append(lens)
        }
        settings.selectedLenses = CameraLens.allCases.filter { current.contains($0) }
    }

    private var lensSectionFooter: String {
        if availableLenses.isEmpty {
            return "当前设备没有可用相机，进入隐蔽相机时会提示无法使用。镜头兼容性通过 AVCaptureDevice.DiscoverySession 的 supportedMultiCamDeviceSets 动态查询。"
        }

        var lines: [String] = []
        if selectedLenses.isEmpty {
            lines.append("当前未选择镜头；进入相机时会自动回退到第一个可用镜头。")
        } else {
            let names = selectedLenses.map { $0.displayName }.joined(separator: " + ")
            if selectedLenses.count == 2 {
                lines.append("当前：\(names) · 双摄并发（AVCaptureMultiCamSession）。两路镜头各自生成独立文件，文件名带 _BackWide、_BackUltraWide、_BackTelephoto、_Front 等镜头标识。")
            } else {
                lines.append("当前：\(names) · 标准单摄会话（AVCaptureSession）。")
            }
        }

        if !hardware.isMultiCamHardwareSupported {
            lines.append("本机不支持多摄会话（AVCaptureMultiCamSession），只能使用单个镜头；其余镜头已置灰并标注不兼容。")
        } else if singleSelectedLens != nil {
            lines.append("已勾选 1 个镜头：硬件不兼容的其他镜头已置灰并标注。再勾选 1 个兼容镜头后将使用多摄会话，最多同时选择 2 个镜头。")
        } else {
            lines.append("已选满 2 个镜头：取消其中一个后，才能改选其他镜头。切换镜头将在下次进入隐蔽相机时生效。")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: - Video

    private var videoSection: some View {
        Section {
            Picker("视频分辨率", selection: $settings.videoResolution) {
                ForEach(VideoResolution.allCases) { resolution in
                    Text(resolution.title).tag(resolution)
                }
            }

            Picker("视频编码", selection: $settings.videoCodec) {
                ForEach(VideoCodec.allCases) { codec in
                    Text(codec.title).tag(codec)
                }
            }
        } header: {
            Text("视频设置")
        } footer: {
            Text(videoFooter)
        }
    }

    private var videoFooter: String {
        if isDualSelected {
            return "双摄兼容性提示：双路并发时上限为 1080p 30fps。选择 4K 会自动降为 1080p；系统会按“1080p binned → 1080p → 720p binned → 720p”依次尝试，并在每次提交后校验 hardwareCost ≤ 1.0 与 systemPressureCost，超出硬件负载时自动回退，避免总线带宽溢出导致黑屏或闪退。"
        }
        let base = "单摄模式按所选分辨率以 30fps 录制；若设备没有对应的 16:9 格式，会自动选择最接近的可用格式。双摄并发时会自动限制到 1080p 30fps 并在必要时使用 binned 格式。"
        if settings.livePhotoEnabled || settings.proRAWEnabled {
            return base + " 启用系统实况照片或 Apple Pro RAW 时，单摄会话按系统 .photo 拍照管线运行，录像使用预览尺寸视频帧，分辨率与画幅可能低于所选设置。"
        }
        return base
    }

    // MARK: - Photo

    private var photoSection: some View {
        Section {
            Toggle(isOn: $settings.livePhotoEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("实况照片（Live Photo）")
                    Text("单摄且系统允许严格静音时，优先拍摄真实系统实况照片（始终无声、不添加麦克风输入，照片与 .mov 配对保存）；受限地区、双摄、不支持或开启“录像时同时录音”时自动回退为约 2 秒静音短片。查看器内长按照片或点按 LIVE 标记播放。实况短片随照片一起保存和管理（删除、恢复、导出），不会单独显示在“视频”中。与 Apple Pro RAW 互斥。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(AppTheme.accent)

            Toggle(isOn: $settings.proRAWEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Apple Pro RAW（DNG 原片）")
                    Text("单摄、Pro 机型支持所选镜头且系统允许严格静音时，优先保存真实 Apple ProRAW DNG；双摄、非 Pro 镜头、不支持或受限地区自动回退为无损 TIFF。与实况照片互斥。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(AppTheme.accent)

            Picker("照片格式", selection: $settings.photoFormat) {
                ForEach(PhotoFormat.allCases) { format in
                    Text(format.title).tag(format)
                }
            }
            .disabled(settings.proRAWEnabled)

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("照片画质")
                        .font(.system(size: 15))
                    Spacer()
                    Text("\(Int((settings.photoQuality * 100).rounded()))%")
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundColor(AppTheme.secondaryLabel)
                }
                Slider(value: $settings.photoQuality, in: 0.4...1.0, step: 0.02)
                    .tint(AppTheme.accent)
            }
            .padding(.vertical, 2)
            .disabled(settings.proRAWEnabled)
            .opacity(settings.proRAWEnabled ? 0.5 : 1.0)
        } header: {
            Text("照片设置")
        } footer: {
            Text(photoFooter)
        }
    }

    private var photoFooter: String {
        if settings.proRAWEnabled {
            return "Apple Pro RAW 已开启：单摄、支持所选镜头的 Pro 机型且系统确认可严格静音时，保存真实 DNG 原片（照片格式与画质设置暂不生效）；双摄、非 Pro 镜头、不支持或受限地区自动回退为无损 TIFF。与实况照片互斥，开启一个会自动关闭另一个。所有内容只加密保存在图库，绝不写入系统相册。"
        }
        if settings.livePhotoEnabled {
            return "实况照片已开启：单摄且系统确认可严格静音时，使用系统 Live Photo（始终无声，不添加麦克风输入；照片按 \(settings.photoFormat.title) 编码，配对 .mov 同步加密）；受限地区、双摄、不支持或开启“录像时同时录音”时自动回退为约 2 秒静音短片，录像仍可正常录音。与 Apple Pro RAW 互斥。"
        }
        return "普通拍照继续由视频流取帧编码为 \(settings.photoFormat.title)，不使用系统快门，全程物理静音且无闪光灯。可开启实况照片（真实 Live Photo / 静音短片回退）或 Apple Pro RAW（真实 DNG / 无损 TIFF 回退），两者互斥。画质越高，文件越大。"
    }

    // MARK: - Behavior

    private var behaviorSection: some View {
        Section {
            Toggle(isOn: $settings.recordAudio) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("录像时同时录音")
                    Text("默认关闭。仅在开启后首次录像时才会请求麦克风权限；双摄时若音频无法加入会自动回退为无声录像。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(AppTheme.accent)

            Toggle(isOn: $settings.hapticsEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("微弱震动反馈")
                    Text("拍照轻震 1 下；开始录像震 2 下；停止录像震 1 下。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(AppTheme.accent)

            Toggle(isOn: $settings.indicatorEnabled) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("极暗像素指示点")
                    Text("黑屏右下角显示 2×2 pt 极暗微光点：拍照微闪一下，录像时暗红缓慢呼吸闪烁，便于暗处确认状态。此开关只控制 App 自绘的暗红微光点，不能关闭或调暗 iOS 系统的绿色相机指示点。")
                        .font(.system(size: 11))
                        .foregroundColor(AppTheme.secondaryLabel)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(AppTheme.accent)
        } header: {
            Text("盲操辅助反馈")
        } footer: {
            Text("相机打开期间屏幕保持常亮（禁用自动锁屏），屏幕亮度强制降到最低并持续锁定，系统自动亮度、控制中心等都无法调高，退出相机、锁屏或切到后台时恢复原亮度。默认绝对静音，强制关闭闪光灯与手电筒。相机运行时状态栏/灵动岛的绿色指示点是 iOS 系统强制显示的隐私标记，任何 App 都无法隐藏或调暗。")
        }
    }

    // MARK: - Notes

    private var notesSection: some View {
        Section {
            noteRow(
                icon: "speaker.slash.fill",
                title: "严格静音优先（iOS 18+）",
                detail: "仅当 AVCapturePhotoOutput 报告 isShutterSoundSuppressionSupported 为真（系统允许抑制快门声）时，才在单摄模式启用真实 Live Photo 或 Apple Pro RAW，并在每次拍摄显式开启快门静音；否则（例如受快门声限制的地区）自动回退到视频流取帧 + 静音短片 / 无损 TIFF。双摄与普通拍照始终使用视频流取帧，不使用系统快门。"
            )
            noteRow(
                icon: "livephoto",
                title: "实况与 Pro RAW（互斥）",
                detail: "真实实况照片仅在单摄可用时保存照片 + 配对 .mov，且始终不添加麦克风输入、保持无声（开启“录像时同时录音”时自动使用静音短片回退，保证录像仍可录音）。真实 ProRAW 仅在单摄且支持所选镜头的机型保存 DNG；回退模式分别生成约 2 秒静音短片（.mp4）与无损 TIFF。所有原图、实况内容与编辑副本都加密存储，不会出现在系统相册。实况短片随照片一起保存、删除、恢复和导出，不会单独显示在“视频”中。"
            )
            noteRow(
                icon: "bolt.slash.fill",
                title: "无闪光灯 / 手电筒",
                detail: "拍照与录像都不会点亮闪光灯或手电筒，也不会写入系统相册；成果直接加密存入图库默认文件夹。"
            )
            noteRow(
                icon: "rectangle.stack.fill",
                title: "双摄独立文件",
                detail: "双摄同时拍照或录像时，每路镜头各生成一份独立文件并带镜头标识；两路视频分别由独立的 AVAssetWriter 写入。"
            )
            noteRow(
                icon: "hand.tap.fill",
                title: "音量下键盲拍",
                detail: "相机运行时通过离屏 MPVolumeView 与音量 KVO 监听音量下键并防抖；若媒体音量为 0 会静默微调至 0.06 解决“音量键死锁”，每次拍照后自动复位，退出黑屏时恢复原音量。"
            )
        } header: {
            Text("工作方式")
        }
    }

    private func noteRow(icon: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(AppTheme.accent)
                .frame(width: 24)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(AppTheme.label)
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundColor(AppTheme.secondaryLabel)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }
}
