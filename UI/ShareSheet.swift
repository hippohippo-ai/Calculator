import SwiftUI
import UIKit

/// Wraps `UIActivityViewController`. Both the completion handler and the SwiftUI
/// `onDisappear` of this wrapper call back so the exporter can erase the temporary
/// directory even if the user swipes the sheet down.
struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    let onComplete: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            DispatchQueue.main.async {
                onComplete()
            }
        }
        return controller
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
