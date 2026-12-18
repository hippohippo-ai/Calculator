import SwiftUI

/// Optional 2x2 pt indicator placed in a far corner of the black camera screen.
///
/// - Idle: a barely visible dim dark-red pixel (opacity 0.04).
/// - Photo: a short, very dim flash that decays over 0.28 s.
/// - Recording: a slow dark-red breathing pulse between opacity 0.035 and 0.185.
struct CameraIndicatorView: View {
    let isRecording: Bool
    let capturePulse: Int

    @State private var flashStart: Date?

    private let flashDuration: TimeInterval = 0.28
    private let breathingPeriod: Double = 2.4

    var body: some View {
        TimelineView(.animation(minimumInterval: 0.1)) { timeline in
            let visual = visualState(at: timeline.date)
            Rectangle()
                .fill(visual.color)
                .frame(width: 2, height: 2)
                .opacity(visual.opacity)
        }
        .frame(width: 2, height: 2)
        .onChange(of: capturePulse) { _, _ in
            flashStart = Date()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func visualState(at now: Date) -> (color: Color, opacity: Double) {
        let darkRed = Color(red: 0.72, green: 0.07, blue: 0.07)

        if let start = flashStart {
            let elapsed = now.timeIntervalSince(start)
            if elapsed >= 0, elapsed < flashDuration {
                let remaining = 1.0 - elapsed / flashDuration
                let opacity = max(0.06, 0.32 * remaining * remaining + 0.05)
                return (Color(red: 1.0, green: 0.48, blue: 0.42), opacity)
            }
        }

        if isRecording {
            let phase = now.timeIntervalSinceReferenceDate * 2.0 * Double.pi / breathingPeriod
            let opacity = 0.11 - 0.075 * cos(phase) // 0.035 ... 0.185
            return (darkRed, opacity)
        }

        return (darkRed, 0.04)
    }
}
