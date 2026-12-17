import SwiftUI
import QuickLook
import UIKit

/// Thin wrapper around `QLPreviewController` for a single decrypted temporary file.
struct QuickLookView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        guard context.coordinator.url != url else { return }
        context.coordinator.url = url
        uiViewController.reloadData()
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL

        init(url: URL) {
            self.url = url
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            let item = DecryptedPreviewItem()
            item.previewItemURL = url
            item.previewItemTitle = url.lastPathComponent
            return item
        }
    }

    private final class DecryptedPreviewItem: NSObject, QLPreviewItem {
        var previewItemURL: URL?
        var previewItemTitle: String?
    }
}

/// Sheet that decrypts an “Others” item into the protected `tmp/viewer` directory and
/// previews it with Quick Look. The temporary file is removed when the sheet disappears.
struct QuickLookSheet: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    let item: VaultItem

    @State private var preparedURL: URL?
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var repository: VaultRepository { appModel.repository }

    var body: some View {
        Group {
            if let url = preparedURL {
                QuickLookView(url: url)
                    .ignoresSafeArea()
            } else if isLoading {
                ZStack {
                    AppTheme.background.ignoresSafeArea()
                    VStack(spacing: 14) {
                        ProgressView()
                            .tint(AppTheme.accent)
                        Text("正在解密并准备预览…")
                            .font(.footnote)
                            .foregroundColor(AppTheme.secondaryLabel)
                    }
                }
            } else {
                ZStack {
                    AppTheme.background.ignoresSafeArea()
                    VStack(spacing: 14) {
                        Image(systemName: "doc.badge.exclamationmark")
                            .font(.system(size: 40))
                            .foregroundColor(AppTheme.secondaryLabel)
                        Text("无法预览该文件")
                            .font(.headline)
                            .foregroundColor(AppTheme.label)
                        Text(errorMessage ?? "文件可能已损坏或已被删除。")
                            .font(.footnote)
                            .foregroundColor(AppTheme.secondaryLabel)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 32)
                        Button("关闭") {
                            dismiss()
                        }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 22)
                        .padding(.vertical, 10)
                        .background(AppTheme.accent)
                        .foregroundColor(.white)
                        .clipShape(Capsule())
                        .padding(.top, 4)
                    }
                }
            }
        }
        .task(id: item.id) {
            await prepare()
        }
        .onDisappear {
            if let url = preparedURL {
                repository.removeViewerFile(at: url)
                preparedURL = nil
            }
        }
    }

    private func prepare() async {
        isLoading = true
        errorMessage = nil
        do {
            let url = try await repository.prepareViewerFileAsync(for: item)
            // The repository continuation is not cancellation-aware. If the sheet already
            // closed, erase the decrypted temporary file immediately.
            guard !Task.isCancelled else {
                repository.removeViewerFile(at: url)
                return
            }
            preparedURL = url
        } catch {
            guard !Task.isCancelled else { return }
            errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
        isLoading = false
    }
}
