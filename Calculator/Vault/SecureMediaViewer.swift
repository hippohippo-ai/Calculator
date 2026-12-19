import SwiftUI
import UIKit
import AVFoundation
import AVKit

/// Full-screen secure paged viewer for photos and videos.
///
/// - Only the currently selected page is mounted, so swiping away immediately tears down
///   its decrypted temporary files and video player.
/// - Photos are decrypted fully in memory and never touch disk. A Live photo's companion
///   clip (`.mov` for system Live Photos or `.mp4` for the silent fallback) is decrypted
///   into a `.complete`-protected file under `tmp/viewer` and played with `AVPlayer`:
///   inline while the photo is pressed, or full-screen with controls from the LIVE badge.
///   The temporary file is removed as soon as the page closes.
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
    /// Decrypted Live companion clip (`.mov` or `.mp4`), played while pressing the photo
    /// or full-screen from the LIVE badge.
    @State private var preparedLiveURL: URL?
    @State private var isLivePressing = false
    @State private var isLivePlayerPresented = false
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
        .fullScreenCover(isPresented: $isLivePlayerPresented) {
            if let liveURL = preparedLiveURL {
                livePlayerOverlay(url: liveURL)
            }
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

    /// Unedited Live photo. Mirrors the gallery thumbnail badge so the viewer always shows
    /// LIVE for the same items, even while the clip is still being prepared.
    private var hasLivePhoto: Bool {
        item.isLivePhoto && !item.isEdited
    }

    /// Companion-clip playback works the same for system Live Photo `.mov` movies and
    /// legacy `.mp4` silent clips. It is only available while the photo shows its unedited
    /// original; editing keeps the original and its clip intact, so reverting restores it.
    private var livePlaybackEnabled: Bool {
        hasLivePhoto && preparedLiveURL != nil
    }

    @ViewBuilder
    private var photoContent: some View {
        if let image = photoImage {
            ZStack {
                ZoomableImageView(
                    image: image,
                    onLongPressChanged: livePlaybackEnabled ? { pressing in
                        isLivePressing = pressing
                        if pressing {
                            isLivePlayerPresented = false
                        }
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
        if livePlaybackEnabled {
            Button {
                isLivePressing = false
                isLivePlayerPresented = true
            } label: {
                badgeLabel(icon: "livephoto", text: "LIVE · 点按或长按播放")
            }
            .buttonStyle(.plain)
            .accessibilityLabel("播放实况视频")
        } else if hasLivePhoto {
            badgeLabel(icon: "livephoto", text: "LIVE")
        } else if item.isEdited {
            badgeLabel(icon: "crop.rotate", text: "已编辑 · 显示修改后的版本")
        }
    }

    /// Full-screen playback of the decrypted Live companion clip with standard controls.
    /// Presented as a full-screen cover so the viewer's filename header stays underneath.
    private func livePlayerOverlay(url: URL) -> some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            SecureVideoPlayerView(url: url)
                .ignoresSafeArea()

            VStack {
                HStack {
                    Spacer()
                    Button {
                        isLivePlayerPresented = false
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 36, height: 36)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.6))
                    }
                    .accessibilityLabel("关闭实况视频")
                    .padding(.trailing, 14)
                    .padding(.top, 6)
                }
                Spacer()
            }
        }
        .statusBarHidden(true)
        .preferredColorScheme(.dark)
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
        isLivePressing = false
        isLivePlayerPresented = false
        photoImage = nil
        if let url = preparedVideoURL {
            repository.removeViewerFile(at: url)
            preparedVideoURL = nil
        }
        if let url = preparedLiveURL {
            repository.removeViewerFile(at: url)
            preparedLiveURL = nil
        }
        switch item.mediaKind {
        case .photo:
            let image = await repository.loadPhotoAsync(for: item)
            guard !Task.isCancelled else { return }
            photoImage = image
            if image == nil {
                errorMessage = "图片解密失败或文件已损坏。"
            }
            isLoading = false
            if image != nil, item.isLivePhoto, !item.isEdited, let liveName = item.liveVideoFileName {
                await loadLiveClip(encryptedFileName: liveName)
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

    /// Decrypts the Live companion clip (system `.mov` or silent `.mp4`) into a protected
    /// temporary file, remuxes legacy fragmented MP4s when needed, verifies that `AVPlayer`
    /// can actually play it, and exposes it for long-press or full-screen playback. A missing
    /// or unplayable clip never blocks the still photo; the LIVE badge stays visible and
    /// playback becomes available once the clip is ready.
    private func loadLiveClip(encryptedFileName: String) async {
        do {
            let url = try await repository.prepareAuxiliaryViewerFileAsync(
                encryptedFileName: encryptedFileName,
                originalName: liveClipFileName()
            )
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
            guard await isPlayableVideo(at: playbackURL) else {
                repository.removeViewerFile(at: playbackURL)
                return
            }
            preparedLiveURL = playbackURL
        } catch {
            // Live motion is optional; keep showing the still photo.
        }
    }

    /// Matches the export naming (`<photo stem>_Live.<ext>`) so the decrypted temporary
    /// file has the correct container extension for AVPlayer.
    private func liveClipFileName() -> String {
        let nsName = item.displayName as NSString
        let stem = nsName.deletingPathExtension
        let base = stem.isEmpty ? item.displayName : stem
        return "\(base)_Live.\(item.liveVideoExtension)"
    }

    private func isPlayableVideo(at url: URL) async -> Bool {
        let asset = AVURLAsset(url: url)
        guard let playable = try? await asset.load(.isPlayable), playable else { return false }
        let tracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
        return !tracks.isEmpty
    }

    private func cleanup() {
        isLivePressing = false
        isLivePlayerPresented = false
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

/// Plays a decrypted Live companion clip while the user holds their finger on the photo.
/// The player loops the clip and is paused and released as soon as the view is removed.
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
    private let playerLayer = AVPlayerLayer()
    private var endObserver: NSObjectProtocol?

    init(url: URL) {
        let item = AVPlayerItem(url: url)
        let player = AVPlayer(playerItem: item)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.actionAtItemEnd = .none
        self.player = player
        super.init(frame: .zero)
        backgroundColor = .black
        playerLayer.player = player
        playerLayer.videoGravity = .resizeAspect
        layer.addSublayer(playerLayer)
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self = self else { return }
            self.player.seek(to: .zero)
            self.player.play()
        }
        player.play()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        playerLayer.frame = bounds
        CATransaction.commit()
    }

    func stop() {
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
            self.endObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    deinit {
        if let endObserver = endObserver {
            NotificationCenter.default.removeObserver(endObserver)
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
        // Keep decrypted media off AirPlay, external screens and Picture in Picture.
        player.allowsExternalPlayback = false
        controller.player = player
        controller.allowsPictureInPicturePlayback = false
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
