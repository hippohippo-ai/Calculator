import SwiftUI
import MediaPlayer
import UIKit

/// Places an off-screen `MPVolumeView` inside the black camera screen. Its internal
/// `UISlider` is driven by `VolumeButtonMonitor` to raise/reset/restore system volume
/// without showing any system volume HUD.
struct HiddenVolumeView: UIViewRepresentable {
    let monitor: VolumeButtonMonitor

    func makeUIView(context: Context) -> HiddenVolumeHostView {
        let view = HiddenVolumeHostView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.monitor = monitor
        return view
    }

    func updateUIView(_ uiView: HiddenVolumeHostView, context: Context) {
        uiView.monitor = monitor
    }
}

final class HiddenVolumeHostView: UIView {
    weak var monitor: VolumeButtonMonitor?

    private let volumeView = MPVolumeView(frame: CGRect(x: -400, y: -400, width: 140, height: 44))

    override init(frame: CGRect) {
        super.init(frame: frame)
        volumeView.showsRouteButton = false
        volumeView.showsVolumeSlider = true
        volumeView.isUserInteractionEnabled = false
        addSubview(volumeView)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let monitor = monitor {
            monitor.attach(volumeView: volumeView)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // Keep the system volume view outside the visible screen area at all times.
        volumeView.frame = CGRect(x: -400, y: -400, width: 140, height: 44)
    }
}
