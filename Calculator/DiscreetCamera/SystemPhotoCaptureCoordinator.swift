import Foundation
import AVFoundation

/// Completes one real system photo capture through `AVCapturePhotoOutput`.
///
/// Only created after the session builder verified `isShutterSoundSuppressionSupported`;
/// every request also sets `isShutterSoundSuppressionEnabled = true`. Handles either a real
/// Live Photo (still data plus the system-paired `.mov` file) or an Apple ProRAW DNG.
final class SystemPhotoCaptureCoordinator: NSObject, AVCapturePhotoCaptureDelegate {
    private let mode: CameraPhotoCaptureMode
    private let lens: CameraLens
    private let recordedAt: Date
    private let outputURL: URL
    private let liveMovieURL: URL?
    private let completion: (Result<PendingCameraMedia, CameraError>) -> Void

    private let lock = NSLock()
    private var photoData: Data?
    private var photoFailure: CameraError?
    /// True only after `didFinishProcessingLivePhotoToMovieFileAt` reported that the
    /// paired movie file is complete and ready to be consumed.
    private var liveMovieDelivered = false
    private var liveMovieError: Error?
    private var didFinish = false

    init(
        mode: CameraPhotoCaptureMode,
        lens: CameraLens,
        recordedAt: Date,
        outputURL: URL,
        liveMovieURL: URL?,
        completion: @escaping (Result<PendingCameraMedia, CameraError>) -> Void
    ) {
        self.mode = mode
        self.lens = lens
        self.recordedAt = recordedAt
        self.outputURL = outputURL
        self.liveMovieURL = liveMovieURL
        self.completion = completion
        super.init()
        // Guarantee teardown/hard-lock can always drain even if AVFoundation never delivers
        // didFinishCaptureFor (for example a stalled capture pipeline).
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) { [weak self] in
            self?.finishOnTimeoutIfNeeded()
        }
    }

    // MARK: - AVCapturePhotoCaptureDelegate

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if error != nil {
            lock.lock()
            photoFailure = .photoFailed
            lock.unlock()
            return
        }
        guard let data = photo.fileDataRepresentation(), !data.isEmpty else {
            lock.lock()
            photoFailure = .photoFailed
            lock.unlock()
            return
        }
        lock.lock()
        photoData = data
        lock.unlock()
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingLivePhotoToMovieFileAt outputFileURL: URL,
        duration: CMTime,
        photoDisplayTime: CMTime,
        resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        lock.lock()
        liveMovieDelivered = true
        liveMovieError = error
        lock.unlock()
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings,
        error: Error?
    ) {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let data = photoData
        let photoFailure = photoFailure
        let liveMovieError = liveMovieError
        let liveMovieDelivered = liveMovieDelivered
        lock.unlock()
        // Only pair a movie that the system explicitly finished writing; a movie callback
        // that never arrived can leave a partial, unplayable `.mov` behind.
        finalize(
            data: data,
            photoFailure: photoFailure,
            liveMovieError: liveMovieError,
            allowLivePair: error == nil && liveMovieDelivered
        )
    }

    private func finishOnTimeoutIfNeeded() {
        lock.lock()
        guard !didFinish else {
            lock.unlock()
            return
        }
        didFinish = true
        let data = photoData
        let photoFailure = photoFailure
        let liveMovieError = liveMovieError
        lock.unlock()
        // On a stalled capture keep a still that was already delivered, but never pair a
        // possibly half-written Live movie.
        finalize(data: data, photoFailure: photoFailure, liveMovieError: liveMovieError, allowLivePair: false)
    }

    // MARK: - Finalize

    private func finalize(
        data: Data?,
        photoFailure: CameraError?,
        liveMovieError: Error?,
        allowLivePair: Bool
    ) {
        let fm = FileManager.default
        guard let data = data else {
            try? fm.removeItem(at: outputURL)
            if let liveMovieURL = liveMovieURL {
                try? fm.removeItem(at: liveMovieURL)
            }
            deliver(.failure(photoFailure ?? .photoFailed))
            return
        }

        do {
            try SecureFileStore.writeProtected(data, to: outputURL)
        } catch {
            try? fm.removeItem(at: outputURL)
            if let liveMovieURL = liveMovieURL {
                try? fm.removeItem(at: liveMovieURL)
            }
            deliver(.failure(.writeFailed(error.localizedDescription)))
            return
        }

        // A Live Photo movie is optional for the still to survive: if the system failed to
        // finish the movie or the capture reported an error, discard any partial file and
        // deliver the still on its own.
        if mode == .systemLivePhoto, let movieURL = liveMovieURL {
            let attributes = try? fm.attributesOfItem(atPath: movieURL.path)
            let movieSize = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            if allowLivePair, liveMovieError == nil, fm.fileExists(atPath: movieURL.path), movieSize > 0 {
                validateAndDeliverLiveMovie(at: movieURL)
                return
            }
            try? fm.removeItem(at: movieURL)
        }
        deliverPhoto(liveClipURL: nil)
    }

    /// Verifies that the system-written paired movie is a real, playable video before it is
    /// paired with the still. A truncated or undecodable movie is discarded so the vault
    /// never stores an unplayable Live clip, and the still photo is delivered on its own.
    private func validateAndDeliverLiveMovie(at movieURL: URL) {
        Task {
            let asset = AVURLAsset(url: movieURL)
            let playable = (try? await asset.load(.isPlayable)) ?? false
            let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            let duration = (try? await asset.load(.duration))?.seconds ?? 0
            let valid = playable && !videoTracks.isEmpty && duration.isFinite && duration > 0
            if valid {
                do {
                    try SecureFileStore.setCompleteProtection(at: movieURL)
                    self.deliverPhoto(liveClipURL: movieURL)
                    return
                } catch {
                    // Fall through and discard the unusable movie.
                }
            }
            try? FileManager.default.removeItem(at: movieURL)
            self.deliverPhoto(liveClipURL: nil)
        }
    }

    private func deliverPhoto(liveClipURL: URL?) {
        let pending = PendingCameraMedia(
            mediaType: .photo,
            fileURL: outputURL,
            lens: lens,
            recordedAt: recordedAt,
            liveClipURL: liveClipURL
        )
        deliver(.success(pending))
    }

    /// Always reports on the main queue exactly once.
    private func deliver(_ result: Result<PendingCameraMedia, CameraError>) {
        DispatchQueue.main.async {
            self.completion(result)
        }
    }
}
