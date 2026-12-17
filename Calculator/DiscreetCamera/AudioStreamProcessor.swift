import Foundation
import AVFoundation

/// Receives microphone sample buffers from `AVCaptureAudioDataOutput` and fans them out
/// to every recording lens. When recording audio is disabled, or permission was denied,
/// this processor is never created and the capture session has no audio input at all.
final class AudioStreamProcessor: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue: DispatchQueue
    private var targets: [LensStreamProcessor] = []

    override init() {
        self.queue = DispatchQueue(label: "com.discreetvault.camera.audio", qos: .userInitiated)
        super.init()
    }

    /// Must be called before the session starts so targets are in place before audio flows.
    func setTargets(_ targets: [LensStreamProcessor]) {
        queue.async { [weak self] in
            self?.targets = targets
        }
    }

    func stopForwarding() {
        queue.async { [weak self] in
            self?.targets = []
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        let currentTargets = targets
        for target in currentTargets {
            target.appendAudio(sampleBuffer: sampleBuffer)
        }
    }
}
