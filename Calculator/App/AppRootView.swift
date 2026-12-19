import SwiftUI

/// Root container: switches between calculator, vault and discreet camera, hosts the
/// app-level alert, the share sheet, and the import/export progress overlays.
struct AppRootView: View {
    @EnvironmentObject private var appModel: AppModel

    var body: some View {
        ZStack {
            Group {
                switch appModel.screen {
                case .calculator:
                    CalculatorView()
                        .id(appModel.calculatorResetID)
                        .transition(.opacity)
                case .vault:
                    VaultHomeView()
                        .transition(.opacity)
                case .camera:
                    DiscreetCameraView()
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.16), value: appModel.screen)

            if appModel.isCovered || (appModel.isSceneCaptured && appModel.screen != .calculator) {
                Color.black
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .zIndex(10)
            }

            if let progress = appModel.exportProgress {
                ExportProgressOverlay(progress: progress) {
                    appModel.cancelExport()
                }
                .transition(.opacity)
                .zIndex(20)
            }

            if let progress = appModel.importProgress {
                ImportProgressOverlay(progress: progress)
                    .transition(.opacity)
                    .zIndex(21)
            }
        }
        .animation(.easeInOut(duration: 0.18), value: appModel.isCovered)
        .animation(.easeInOut(duration: 0.18), value: appModel.isSceneCaptured)
        .animation(.easeInOut(duration: 0.18), value: appModel.exportProgress != nil)
        .animation(.easeInOut(duration: 0.18), value: appModel.importProgress != nil)
        .preferredColorScheme(.dark)
        .alert(item: $appModel.alert) { alert in
            alert.swiftUIAlert
        }
        .sheet(item: $appModel.shareRequest) { request in
            ShareSheet(items: [request.url]) {
                appModel.finishShare(request)
            }
            .onDisappear {
                appModel.finishShare(request)
            }
            .ignoresSafeArea()
        }
    }
}

/// Blocking overlay shown while an archive is being decrypted and packaged
/// (plain ZIP or encrypted ZIP / 7z).
struct ExportProgressOverlay: View {
    let progress: ExportProgressInfo
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: progress.isPlain ? "doc.zipper" : "lock.doc.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                Text(progress.isPlain ? "正在导出" : "正在加密导出")
                    .font(.headline)
                ProgressView(value: min(max(progress.fraction, 0.0), 1.0))
                    .progressViewStyle(.linear)
                    .tint(AppTheme.accent)
                Text(progress.message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text("\(Int((min(max(progress.fraction, 0.0), 1.0) * 100).rounded()))%")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                Button(role: .destructive) {
                    onCancel()
                } label: {
                    Text("取消导出")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.bordered)
                .tint(AppTheme.danger)
                .padding(.top, 4)
            }
            .padding(22)
            .frame(maxWidth: 300)
            .background(AppTheme.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 24, x: 0, y: 12)
            .padding(.horizontal, 32)
        }
    }
}

/// Blocking overlay shown while selected photo-library or document items are encrypted.
struct ImportProgressOverlay: View {
    let progress: ImportProgressInfo

    var body: some View {
        ZStack {
            Color.black.opacity(0.62)
                .ignoresSafeArea()
            VStack(spacing: 16) {
                Image(systemName: "square.and.arrow.down.on.square.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .foregroundColor(AppTheme.accent)
                Text("正在加密导入")
                    .font(.headline)
                if let fraction = progress.fraction {
                    ProgressView(value: min(max(fraction, 0.0), 1.0))
                        .progressViewStyle(.linear)
                        .tint(AppTheme.accent)
                } else {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(AppTheme.accent)
                }
                Text(progress.message)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                Text("导入完成前请保持应用在前台。")
                    .font(.caption2)
                    .foregroundColor(AppTheme.tertiaryLabel)
            }
            .padding(22)
            .frame(maxWidth: 300)
            .background(AppTheme.secondaryBackground)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .shadow(color: .black.opacity(0.35), radius: 24, x: 0, y: 12)
            .padding(.horizontal, 32)
        }
    }
}
