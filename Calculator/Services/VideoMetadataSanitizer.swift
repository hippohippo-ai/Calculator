import Foundation
import AVFoundation

/// Result box shared between the export task and the waiting export worker.
private final class VideoSanitizeState: @unchecked Sendable {
    var succeeded = false
}

/// Removes location, device and capture metadata from QuickTime/MP4 movies by re-muxing
/// the compressed tracks (passthrough, no re-encode) with an empty metadata list and the
/// system sharing metadata filter. A Live Photo's paired .mov and ordinary videos use the
/// same path.
enum VideoMetadataSanitizer {
    static let supportedExtensions: Set<String> = ["mov", "mp4", "m4v"]

    /// Sanitizes the movie at fileURL in place. Returns true when the file is safe to
    /// export (sanitized, or an unsupported container left unchanged), and false when a
    /// supported movie could not be sanitized, the wait timed out, or shouldCancel became
    /// true; the caller must not export the file in those cases.
    /// Blocking; call only from the background export worker.
    static func sanitizeInPlaceIfSupported(
        at fileURL: URL,
        shouldCancel: () -> Bool = { false }
    ) -> Bool {
        let ext = fileURL.pathExtension.lowercased()
        guard supportedExtensions.contains(ext) else { return true }

        let fm = FileManager.default
        let asset = AVURLAsset(url: fileURL)
        guard let session = AVAssetExportSession(
            asset: asset,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            return false
        }
        // Keep the output container matched to the file extension so an mp4 asset can
        // never be rewritten as a QuickTime mov (or vice versa) behind the same suffix.
        let candidates: [AVFileType]
        switch ext {
        case "mov":
            candidates = [.mov]
        case "m4v":
            candidates = [.m4v, .mp4]
        default:
            candidates = [.mp4]
        }
        guard let outputType = candidates.first(where: { session.supportedFileTypes.contains($0) }) else {
            return false
        }
        let temporaryExtension: String
        if outputType == .mov {
            temporaryExtension = "mov"
        } else if outputType == .m4v {
            temporaryExtension = "m4v"
        } else {
            temporaryExtension = "mp4"
        }
        let temporaryURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".clean-\(UUID().uuidString).\(temporaryExtension)")
        defer { try? fm.removeItem(at: temporaryURL) }

        session.metadata = []
        session.metadataItemFilter = .forSharing()
        session.shouldOptimizeForNetworkUse = false

        let state = VideoSanitizeState()
        let semaphore = DispatchSemaphore(value: 0)
        let task = Task {
            do {
                try await session.export(to: temporaryURL, as: outputType)
                state.succeeded = true
            } catch {
                state.succeeded = false
            }
            semaphore.signal()
        }

        // Poll so a user cancel stops the wait promptly, and bound the total wait so an
        // export worker can never hang forever on a malformed movie.
        let deadline = Date().addingTimeInterval(120)
        while true {
            if semaphore.wait(timeout: .now() + 0.1) == .success {
                break
            }
            if shouldCancel() || Date() >= deadline {
                // Cancelling the Swift concurrency task also cancels the export on iOS 18.
                task.cancel()
                return false
            }
        }
        guard state.succeeded, fm.fileExists(atPath: temporaryURL.path) else {
            return false
        }
        do {
            try SecureFileStore.setCompleteProtection(at: temporaryURL)
            try fm.removeItem(at: fileURL)
            try fm.moveItem(at: temporaryURL, to: fileURL)
            try SecureFileStore.setCompleteProtection(at: fileURL)
            return true
        } catch {
            return false
        }
    }
}
