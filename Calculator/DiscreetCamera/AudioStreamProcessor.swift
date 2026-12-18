import Foundation
import AVFoundation

/// Receives microphone sample buffers from `AVCaptureAudioDataOutput` and fans them out
/// to every recording lens. When recording audio is disabled, or permission was denied,
/// this processor is never created and the capture session has no audio input at all.
/// While no recording is active, incoming sample buffers are dropped before any
/// per-lens queue dispatch so an idle camera does not spin on ~40 audio callbacks/second.
final class AudioStreamProcessor: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    let queue: DispatchQueue
    private var targets: [LensStreamProcessor] = []
    private let forwardingLock = NSLock()
    private var isForwarding = false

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

    func setForwarding(_ enabled: Bool) {
        forwardingLock.lock()
        isForwarding = enabled
        forwardingLock.unlock()
    }

    func stopForwarding() {
        setForwarding(false)
        queue.async { [weak self] in
            self?.targets = []
        }
    }

    func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        forwardingLock.lock()
        let enabled = isForwarding
        forwardingLock.unlock()
        guard enabled else { return }

        // `captureOutput` runs on `queue`, the same queue that mutates `targets`.
        for target in targets {
            target.appendAudio(sampleBuffer: sampleBuffer)
        }
    }
}
