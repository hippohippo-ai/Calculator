import SwiftUI
import UIKit
import AVKit

/// Full-screen secure viewer for photos and videos.
///
/// - Photos are decrypted fully in memory and never touch disk.
/// - Videos are decrypted into a `.complete`-protected file under `tmp/viewer`, played with
///   `AVPlayerViewController`, and the temporary file is removed as soon as the viewer closes.
struct SecureMediaViewer: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    let item: VaultItem

    @State private var photoImage: UIImage?
    @State private var preparedVideoURL: URL?
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var repository: VaultRepository { appModel.repository }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            content

            VStack {
                HStack(spacing: 12) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                    }
                    .accessibilityLabel("关闭")
                    .padding(.leading, 14)

                    Spacer(minLength: 8)

                    Text(item.originalName)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.middle)

                    Spacer(minLength: 8)

                    Color.clear
                        .frame(width: 36, height: 36)
                        .padding(.trailing, 14)
                }
                .padding(.top, 6)
                .background(
                    LinearGradient(
                        colors: [Color.black.opacity(0.72), Color.black.opacity(0.0)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .ignoresSafeArea(edges: .top)
                )

                Spacer()
            }
            .zIndex(2)
        }
        .statusBarHidden(true)
        .task(id: item.id) {
            await loadContent()
        }
        .onDisappear {
            cleanup()
        }
    }

    @ViewBuilder
    private var content: some View {
        switch item.mediaKind {
        case .photo:
            photoContent
        case .video:
            videoContent
        case .document:
            // Documents are opened through Quick Look from the gallery; this is a safe fallback.
            messageContent(
                icon: "doc",
                title: "请从图库打开此文件",
                detail: "该文件类型使用系统快速查看预览。"
            )
        }
    }

    @ViewBuilder
    private var photoContent: some View {
        if let image = photoImage {
            ZoomableImageView(image: image)
                .ignoresSafeArea()
        } else if isLoading {
            loadingView(text: "正在解密图片…")
        } else {
            messageContent(
                icon: "photo.badge.exclamationmark",
                title: "无法显示图片",
                detail: errorMessage ?? "图片可能已损坏或已被删除。",
                showsCloseButton: true
            )
        }
    }

    @ViewBuilder
    private var videoContent: some View {
        if let url = preparedVideoURL {
            SecureVideoPlayerView(url: url)
                .ignoresSafeArea()
        } else if isLoading {
            loadingView(text: "正在准备安全播放…")
        } else {
            messageContent(
                icon: "video.badge.exclamationmark",
                title: "无法播放视频",
                detail: errorMessage ?? "视频可能已损坏或已被删除。",
                showsCloseButton: true
            )
        }
    }

    private func loadingView(text: String) -> some View {
        VStack(spacing: 14) {
            ProgressView()
                .progressViewStyle(.circular)
                .tint(.white)
                .scaleEffect(1.15)
            Text(text)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.72))
        }
    }

    private func messageContent(
        icon: String,
        title: String,
        detail: String,
        showsCloseButton: Bool = false
    ) -> some View {
        VStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 40, weight: .regular))
                .foregroundColor(.white.opacity(0.55))
            Text(title)
                .font(.headline)
                .foregroundColor(.white)
            Text(detail)
                .font(.footnote)
                .foregroundColor(.white.opacity(0.62))
                .multilineTextAlignment(.center)
                .padding(.horizontal, 36)
            if showsCloseButton {
                Button("返回图库") {
                    dismiss()
                }
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.14))
                .foregroundColor(.white)
                .clipShape(Capsule())
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Loading & cleanup

    private func loadContent() async {
        isLoading = true
        errorMessage = nil
        switch item.mediaKind {
        case .photo:
            let image = await repository.loadPhotoAsync(for: item)
            guard !Task.isCancelled else { return }
            photoImage = image
            if image == nil {
                errorMessage = "图片解密失败或文件已损坏。"
            }
            isLoading = false
        case .video:
            do {
                let url = try await repository.prepareViewerFileAsync(for: item)
                // The repository continuation is not cancellation-aware. If the viewer
                // already closed, erase the decrypted temporary file immediately.
                guard !Task.isCancelled else {
                    repository.removeViewerFile(at: url)
                    return
                }
                preparedVideoURL = url
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            isLoading = false
        case .document:
            isLoading = false
        }
    }

    private func cleanup() {
        if let url = preparedVideoURL {
            repository.removeViewerFile(at: url)
            preparedVideoURL = nil
        }
    }
}

/// `AVPlayerViewController` wrapper with auto-play on first appearance. Playback stops and
/// the player is released when the view is removed.
struct SecureVideoPlayerView: UIViewControllerRepresentable {
    let url: URL

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        let player = AVPlayer(url: url)
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        controller.updatesNowPlayingInfoCenter = false
        context.coordinator.player = player
        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if !context.coordinator.didAutoPlay, uiViewController.player != nil {
            context.coordinator.didAutoPlay = true
            uiViewController.player?.play()
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        coordinator.player?.pause()
        uiViewController.player = nil
        coordinator.player = nil
    }

    final class Coordinator {
        var player: AVPlayer?
        var didAutoPlay = false
    }
}
