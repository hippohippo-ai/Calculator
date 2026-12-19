import SwiftUI
import UIKit

/// Pinch-to-zoom / double-tap-to-zoom image view backed by `UIScrollView`.
struct ZoomableImageView: UIViewRepresentable {
    let image: UIImage
    /// Called with `true` when the user presses and holds on the photo, and `false` when
    /// the press ends or is cancelled. Used to play a Live photo's companion clip.
    var onLongPressChanged: ((Bool) -> Void)? = nil

    func makeUIView(context: Context) -> ZoomingImageScrollView {
        let view = ZoomingImageScrollView(image: image)
        view.onLongPressChanged = onLongPressChanged
        return view
    }

    func updateUIView(_ uiView: ZoomingImageScrollView, context: Context) {
        uiView.onLongPressChanged = onLongPressChanged
        uiView.updateImageIfNeeded(image)
    }
}

final class ZoomingImageScrollView: UIScrollView, UIScrollViewDelegate {
    /// Retained delegate that lets the long-press recognizer run alongside scroll pan/pinch.
    private final class LongPressDelegate: NSObject, UIGestureRecognizerDelegate {
        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }
    }

    var onLongPressChanged: ((Bool) -> Void)?
    private let imageView = UIImageView()
    private let longPressDelegate = LongPressDelegate()
    private var lastBoundsSize: CGSize = .zero
    private let maximumScale: CGFloat = 5.0

    init(image: UIImage) {
        super.init(frame: .zero)
        delegate = self
        backgroundColor = .black
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        alwaysBounceVertical = false
        alwaysBounceHorizontal = false
        bouncesZoom = true
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        minimumZoomScale = 1.0
        maximumZoomScale = maximumScale

        imageView.image = image
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = false
        addSubview(imageView)

        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.2
        longPress.allowableMovement = 40
        longPress.delegate = longPressDelegate
        addGestureRecognizer(longPress)
        updateScrollInterception()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func updateImageIfNeeded(_ image: UIImage) {
        if imageView.image !== image {
            imageView.image = image
            setZoomScale(minimumZoomScale, animated: false)
            updateScrollInterception()
            lastBoundsSize = .zero
            setNeedsLayout()
        }
    }

    /// While the image is at 1x, disable this scroll view's pan gesture so horizontal
    /// swipes reach the enclosing paging `TabView`. Pinch zoom stays enabled; once zoomed
    /// in, panning is re-enabled so the user can inspect the enlarged image.
    private func updateScrollInterception() {
        let zoomed = zoomScale > minimumZoomScale + 0.01
        panGestureRecognizer.isEnabled = zoomed
        alwaysBounceVertical = zoomed
        alwaysBounceHorizontal = zoomed
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.height > 0 else { return }
        if bounds.size != lastBoundsSize {
            let wasAtMinimum = zoomScale <= minimumZoomScale + 0.001
            lastBoundsSize = bounds.size
            if wasAtMinimum {
                zoomScale = minimumZoomScale
                configureImageFrame()
                contentSize = imageView.frame.size
            } else {
                configureImageFrame()
                contentSize = imageView.frame.size
            }
            centerImage()
        }
        updateScrollInterception()
    }

    private func configureImageFrame() {
        guard let image = imageView.image, image.size.width > 0, image.size.height > 0 else {
            imageView.frame = bounds
            return
        }
        let widthRatio = bounds.width / image.size.width
        let heightRatio = bounds.height / image.size.height
        let scale = min(widthRatio, heightRatio)
        imageView.frame = CGRect(
            x: 0,
            y: 0,
            width: image.size.width * scale,
            height: image.size.height * scale
        )
    }

    private func centerImage() {
        let boundsSize = bounds.size
        var frame = imageView.frame
        if frame.size.width < boundsSize.width {
            frame.origin.x = (boundsSize.width - frame.size.width) / 2
        } else {
            frame.origin.x = 0
        }
        if frame.size.height < boundsSize.height {
            frame.origin.y = (boundsSize.height - frame.size.height) / 2
        } else {
            frame.origin.y = 0
        }
        imageView.frame = frame
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? {
        imageView
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centerImage()
        updateScrollInterception()
    }

    @objc private func handleLongPress(_ recognizer: UILongPressGestureRecognizer) {
        let isUnzoomed = zoomScale <= minimumZoomScale + 0.01
        switch recognizer.state {
        case .began:
            // While zoomed in, a slow drag inspects the enlarged photo; it must not start
            // the unzoomed Live clip player over the picture.
            guard isUnzoomed else { return }
            onLongPressChanged?(true)
        case .changed:
            if !isUnzoomed {
                onLongPressChanged?(false)
            }
        case .ended, .cancelled, .failed:
            onLongPressChanged?(false)
        default:
            break
        }
    }

    @objc private func handleDoubleTap(_ recognizer: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale + 0.01 {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let targetScale = min(maximumScale, 2.6)
        let location = recognizer.location(in: imageView)
        let size = CGSize(width: bounds.width / targetScale, height: bounds.height / targetScale)
        let rect = CGRect(
            x: location.x - size.width / 2,
            y: location.y - size.height / 2,
            width: size.width,
            height: size.height
        )
        zoom(to: rect, animated: true)
    }
}
