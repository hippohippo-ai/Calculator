import SwiftUI

/// Pure black blind-operation camera screen.
///
/// Nothing is drawn except an optional 2x2 pt indicator. All camera work is handled by
/// `CameraService`; this view only forwards gestures and keeps the idle timer disabled
/// while visible.
struct DiscreetCameraView: View {
    @EnvironmentObject private var appModel: AppModel
    @EnvironmentObject private var settings: SettingsStore

    var body: some View {
        ZStack {
            Color.black
                .ignoresSafeArea()

            CameraTouchSurfaceView(
                isEnabled: !appModel.isStoppingCamera,
                onTap: {
                    appModel.cameraService.capturePhoto()
                },
                onLongPressStart: {
                    _ = appModel.cameraService.startRecording()
                },
                onLongPressEnd: {
                    appModel.cameraService.stopRecording()
                },
                onSwipeRightExit: {
                    appModel.exitCamera()
                },
                onTwoFingerDoubleTapExit: {
                    appModel.exitCamera()
                }
            )
            .ignoresSafeArea()

            // Off-screen MPVolumeView host used by VolumeButtonMonitor to raise/reset the
            // system volume silently. It must stay in the view hierarchy while in camera mode.
            HiddenVolumeView(monitor: appModel.volumeMonitor)
                .frame(width: 1, height: 1)
                .opacity(0.01)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

            CameraIndicatorOverlay(
                cameraService: appModel.cameraService,
                isEnabled: settings.indicatorEnabled
            )
        }
        .ignoresSafeArea()
        .background(Color.black)
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
    }
}

/// Observes `CameraService` so the indicator can breathe/flash without redrawing the
/// whole camera screen.
private struct CameraIndicatorOverlay: View {
    @ObservedObject var cameraService: CameraService
    let isEnabled: Bool

    var body: some View {
        Group {
            if isEnabled {
                CameraIndicatorView(
                    isRecording: cameraService.isRecording,
                    capturePulse: cameraService.capturePulse
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .padding(4)
        .allowsHitTesting(false)
    }
}
