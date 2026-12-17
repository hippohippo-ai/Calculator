import UIKit

/// Blind-operation haptic feedback. Haptics only fire when the user has enabled them.
enum CameraFeedback {
    /// Photo: one light tap.
    static func photoCaptured() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()
    }

    /// Recording start: two light taps about 130 ms apart.
    static func recordingStarted() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.13) {
            generator.impactOccurred()
        }
    }

    /// Recording stop: one light tap.
    static func recordingStopped() {
        let generator = UIImpactFeedbackGenerator(style: .light)
        generator.prepare()
        generator.impactOccurred()
    }
}
