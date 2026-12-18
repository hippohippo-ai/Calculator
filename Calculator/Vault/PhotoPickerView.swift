import SwiftUI
import PhotosUI

/// Wraps `PHPickerViewController` for multi-selection of photos and videos.
///
/// `PHPickerConfiguration(photoLibrary: .shared())` is required to receive
/// `PHPickerResult.assetIdentifier`, which is needed later if the user chooses to delete
/// the original assets from the system photo library. Presenting the picker never requires
/// photo library permission.
struct PhotoPickerView: UIViewControllerRepresentable {
    let onFinish: ([PHPickerResult]) -> Void

    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var configuration = PHPickerConfiguration(photoLibrary: .shared())
        configuration.filter = .any(of: [.images, .livePhotos, .videos])
        configuration.selectionLimit = 0
        configuration.selection = .ordered
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {
        context.coordinator.parent = self
    }

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        var parent: PhotoPickerView

        init(_ parent: PhotoPickerView) {
            self.parent = parent
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            let callback = parent.onFinish
            let dismissAction = parent.dismiss
            dismissAction()
            if !results.isEmpty {
                // Start importing after the system picker begins dismissing.
                DispatchQueue.main.async {
                    callback(results)
                }
            }
        }
    }
}
