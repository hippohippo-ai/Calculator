import SwiftUI
import UIKit
import AVKit
import Photos
import PhotosUI

/// Full-screen secure paged viewer for photos and videos.
///
/// - Only the currently selected page is mounted, so swiping away immediately tears down
///   its decrypted temporary files and video player.
/// - Photos are decrypted fully in memory and never touch disk. Real system Live Photos
///   instead decrypt the still and paired `.mov` into `.complete`-protected files under
///   `tmp/viewer` only long enough to build a `PHLivePhoto`; both files are removed as soon
///   as the page disappears or the Live Photo fails to build.
/// - Videos are decrypted into a `.complete`-protected file under `tmp/viewer`, played with
///   `AVPlayerViewController`, and the temporary file is removed as soon as the page closes.
struct SecureMediaViewer: View {
    @EnvironmentObject private var appModel: AppModel
    @Environment(\.dismiss) private var dismiss

    let items: [VaultItem]
    @State private var currentItemID: UUID

    init(items: [VaultItem], initialItem: VaultItem) {
        let filtered = items.isEmpty ? [initialItem] : items
        if filtered.contains(where: { $0.id == initialItem.id }) {
            self.items = filtered
        } else {
            self.items = [initialItem] + filtered
        }
        _currentItemID = State(initialValue: initialItem.id)
    }

    private var currentItem: VaultItem {
        items.first(where: { $0.id == currentItemID }) ?? items[0]
    }

    private var currentIndex: Int? {
        items.firstIndex(where: { $0.id == currentItemID })
    }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            TabView(selection: $currentItemID) {
                ForEach(items) { item in
                    Group {
                        if item.id == currentItemID {
                            SingleMediaPageView(item: item) {
                                dismiss()
                            }
                            .environmentObject(appModel)
                        } else {
                            Color.black
                        }
                    }
                    .tag(item.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()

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

                    VStack(spacing: 2) {
                        Text(currentItem.displayName)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundColor(.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        if items.count > 1, let idx = currentIndex {
                            Text("\(idx + 1) / \(items.count)")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundColor(.white.opacity(0.62))
                        }
                    }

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
    }
}

private struct SingleMediaPageView: View {
    @EnvironmentObject private var appModel: AppModel
    let item: VaultItem
    let onClose: () -> Void

    @State private var photoImage: UIImage?
    @State private var preparedVideoURL: URL?
    /// Legacy silent companion clip (`.mp4`), played while pressing the photo.
    @State private var preparedLiveURL: URL?
    /// Temporary still + `.mov` used only to build a real system Live Photo.
    @State private var preparedLivePhotoImageURL: URL?
    @State private var preparedLivePhotoMovieURL: URL?
    @State private var systemLivePhoto: PHLivePhoto?
    @State private var isLivePressing = false
    @State private var isLoading = true
    @State private var errorMessage: String?

    private var repository: VaultRepository { appModel.repository }

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            content
        }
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

    /// Legacy silent-clip playback is only available while the photo shows its unedited
    /// original; editing keeps the original and its clip intact, so reverting restores it.
    private var livePlaybackEnabled: Bool {
        item.isLivePhoto && !item.isSystemLivePhoto && !item.isEdited && preparedLiveURL != nil
    }

    /// Real system Live Photos use the native `PHLivePhotoView` long-press playback.
    private var systemLivePlaybackEnabled: Bool {
        item.isSystemLivePhoto && !item.isEdited && systemLivePhoto != nil
    }

    @ViewBuilder
    private var photoContent: some View {
        if item.isSystemLivePhoto, !item.isEdited, let livePhoto = systemLivePhoto {
            SystemLivePhotoView(livePhoto: livePhoto)
                .ignoresSafeArea()
                .overlay(alignment: .bottomLeading) {
                    photoBadge
                }
        } else if let image = photoImage {
            ZStack {
                ZoomableImageView(
                    image: image,
                    onLongPressChanged: livePlaybackEnabled ? { pressing in
                        isLivePressing = pressing
                    } : nil
                )
                .ignoresSafeArea()

                if isLivePressing, livePlaybackEnabled, let liveURL = preparedLiveURL {
                    LiveClipPlayerView(url: liveURL)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }
            }
            .overlay(alignment: .bottomLeading) {
                photoBadge
            }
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
    private var photoBadge: some View {
        if systemLivePlaybackEnabled || livePlaybackEnabled {
            badgeLabel(icon: "livephoto", text: "LIVE · 长按播放")
        } else if item.isEdited {
            badgeLabel(icon: "crop.rotate", text: "已编辑 · 显示修改后的版本")
        }
    }

    private func badgeLabel(icon: String, text: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .semibold))
            Text(text)
                .font(.system(size: 11, weight: .semibold))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.black.opacity(0.55))
        .clipShape(Capsule())
        .padding(.leading, 16)
        .padding(.bottom, 26)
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
                    onClose()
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
            if image != nil, item.isSystemLivePhoto, !item.isEdited {
                await loadSystemLivePhoto()
            } else if image != nil, item.isLivePhoto, !item.isEdited, let liveName = item.liveVideoFileName {
                do {
                    let url = try await repository.prepareAuxiliaryViewerFileAsync(
                        encryptedFileName: liveName,
                        originalName: "\(item.displayName)_Live.mp4"
                    )
                    guard !Task.isCancelled else {
                        repository.removeViewerFile(at: url)
                        return
                    }
                    preparedLiveURL = url
                } catch {
                    // Live motion is optional; keep showing the still photo.
                }
            }
        case .video:
            do {
                let url = try await repository.prepareViewerFileAsync(for: item)
                // The repository continuation is not cancellation-aware. If the page
                // already closed, erase the decrypted temporary file immediately.
                guard !Task.isCancelled else {
                    repository.removeViewerFile(at: url)
                    return
                }
                let playbackURL = await progressivePlaybackURL(for: url)
                if playbackURL != url {
                    repository.removeViewerFile(at: url)
                }
                guard !Task.isCancelled else {
                    repository.removeViewerFile(at: playbackURL)
                    return
                }
                preparedVideoURL = playbackURL
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            }
            isLoading = false
        case .document:
            isLoading = false
        }
    }

    /// Older app builds wrote fragmented MP4 recordings (`movieFragmentInterval`) that
    /// local `AVPlayer` can reject. When a decrypted video contains fragments, remux it
    /// into a standard progressive MP4 under the same protected viewer temp directory.
    /// If the asset cannot be read or exported, keep playing the original temporary file.
    private func progressivePlaybackURL(for url: URL) async -> URL {
        let asset = AVURLAsset(url: url)
        let containsFragments = (try? await asset.load(.containsFragments)) ?? false
        // Legacy short clips may end before the first fragment, leaving only the `mvex`
        // marker (`canContainFragments`) without any `moof` box.
        let canContainFragments = (try? await asset.load(.canContainFragments)) ?? false
        guard containsFragments || canContainFragments else { return url }
        let outputURL = url.deletingLastPathComponent()
            .appendingPathComponent("progressive-\(UUID().uuidString).mp4")
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            return url
        }
        do {
            try await session.export(to: outputURL, as: .mp4)
            try? SecureFileStore.setCompleteProtection(at: outputURL)
            return outputURL
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            return url
        }
    }

    /// Decrypts the original still and system-paired `.mov` to protected temporary files,
    /// asks PhotoKit for a `PHLivePhoto` (no library access or write), and removes the
    /// temporary files immediately if playback cannot be prepared.
    private func loadSystemLivePhoto() async {
        let imageURL: URL
        do {
            imageURL = try await repository.prepareViewerFileAsync(for: item)
        } catch {
            return
        }
        guard !Task.isCancelled else {
            repository.removeViewerFile(at: imageURL)
            return
        }
        guard let liveName = item.liveVideoFileName else {
            repository.removeViewerFile(at: imageURL)
            return
        }
        let movieURL: URL
        do {
            movieURL = try await repository.prepareAuxiliaryViewerFileAsync(
                encryptedFileName: liveName,
                originalName: "\(item.displayName)_Live.mov"
            )
        } catch {
            repository.removeViewerFile(at: imageURL)
            return
        }
        guard !Task.isCancelled else {
            repository.removeViewerFile(at: imageURL)
            repository.removeViewerFile(at: movieURL)
            return
        }
        preparedLivePhotoImageURL = imageURL
        preparedLivePhotoMovieURL = movieURL
        let livePhoto = await requestLivePhoto(imageURL: imageURL, movieURL: movieURL)
        guard !Task.isCancelled else { return }
        if preparedLivePhotoMovieURL == movieURL, let livePhoto = livePhoto {
            systemLivePhoto = livePhoto
        } else {
            // Keep showing the still photo; Live motion is optional.
            removeSystemLivePhotoFiles()
        }
    }

    private func requestLivePhoto(imageURL: URL, movieURL: URL) async -> PHLivePhoto? {
        await withCheckedContinuation { (continuation: CheckedContinuation<PHLivePhoto?, Never>) in
            let lock = NSLock()
            var didResume = false
            let resumeOnce: (PHLivePhoto?) -> Void = { livePhoto in
                lock.lock()
                let shouldResume = !didResume
                didResume = true
                lock.unlock()
                if shouldResume {
                    continuation.resume(returning: livePhoto)
                }
            }
            PHLivePhoto.request(
                withResourceFileURLs: [movieURL, imageURL],
                placeholderImage: photoImage,
                targetSize: .zero,
                contentMode: .aspectFit
            ) { livePhoto, info in
                let isDegraded = (info[PHLivePhotoInfoIsDegradedKey] as? NSNumber)?.boolValue ?? false
                let isCancelled = (info[PHLivePhotoInfoCancelledKey] as? NSNumber)?.boolValue ?? false
                let hasError = info[PHLivePhotoInfoErrorKey] != nil
                if let livePhoto = livePhoto, !isDegraded {
                    resumeOnce(livePhoto)
                } else if hasError || isCancelled || (livePhoto == nil && !isDegraded) {
                    resumeOnce(nil)
                }
            }
            // Never leave the viewer task suspended if PhotoKit never calls back; the still
            // photo remains visible as the fallback.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) {
                resumeOnce(nil)
            }
        }
    }

    private func removeSystemLivePhotoFiles() {
        systemLivePhoto = nil
        if let url = preparedLivePhotoImageURL {
            repository.removeViewerFile(at: url)
            preparedLivePhotoImageURL = nil
        }
        if let url = preparedLivePhotoMovieURL {
            repository.removeViewerFile(at: url)
            preparedLivePhotoMovieURL = nil
        }
    }

    private func cleanup() {
        isLivePressing = false
        removeSystemLivePhotoFiles()
        if let url = preparedVideoURL {
            repository.removeViewerFile(at: url)
            preparedVideoURL = nil
        }
        if let url = preparedLiveURL {
            repository.removeViewerFile(at: url)
            preparedLiveURL = nil
        }
    }
}

/// Native system Live Photo view for real Live Photos. It shows the still and provides the
/// standard long-press motion playback without Photos library access or writes.
struct SystemLivePhotoView: UIViewRepresentable {
    let livePhoto: PHLivePhoto

    func makeUIView(context: Context) -> PHLivePhotoView {
        let view = PHLivePhotoView()
        view.contentMode = .scaleAspectFit
        view.backgroundColor = .clear
        view.isMuted = true
        view.livePhoto = livePhoto
        view.accessibilityLabel = "实况照片，长按播放"
        return view
    }

    func updateUIView(_ uiView: PHLivePhotoView, context: Context) {
        if uiView.livePhoto !== livePhoto {
            uiView.livePhoto = livePhoto
        }
    }

    static func dismantleUIView(_ uiView: PHLivePhotoView, coordinator: ()) {
        uiView.stopPlayback()
        uiView.livePhoto = nil
    }
}

/// Plays a decrypted Live companion clip while the user holds their finger on the photo.
/// The player is paused and released as soon as the view is removed.
struct LiveClipPlayerView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> LiveClipPlayerUIView {
        LiveClipPlayerUIView(url: url)
    }

    func updateUIView(_ uiView: LiveClipPlayerUIView, context: Context) {}

    static func dismantleUIView(_ uiView: LiveClipPlayerUIView, coordinator: ()) {
        uiView.stop()
    }
}

final class LiveClipPlayerUIView: UIView {
    private let player: AVPlayer
    private let playerLayer: AVPlayerLayer

    init(url: URL) {
        let player = AVPlayer(url: url)
        player.isMuted = true
        player.actionAtItemEnd = .pause
        let playerLayer = AVPlayerLayer(player: player)
        playerLayer.videoGravity = .resizeAspectFill
        self.player = player
        self.playerLayer = playerLayer
        super.init(frame: .zero)
        backgroundColor = .black
        layer.addSublayer(playerLayer)
        player.play()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        playerLayer.frame = bounds
    }

    func stop() {
        player.pause()
        player.replaceCurrentItem(with: nil)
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
