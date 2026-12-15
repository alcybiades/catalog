import SwiftUI
import UIKit
import CatalogCore

/// Images: fit to the screen, pinch or double-tap to zoom, pan when zoomed
/// (a UIScrollView, so zooming feels like Photos).
struct ImageViewer: FileViewer {
    static let identifier = "image"
    static let kinds: Set<FileKind> = [.image]

    static func makeView(for file: OpenedFile) -> AnyView {
        AnyView(ImageFileView(file: file))
    }
}

struct ImageFileView: View {
    let file: OpenedFile
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                ZoomableImage(image: image)
                    .ignoresSafeArea(edges: .bottom)
                    .accessibilityIdentifier("image.viewer")
                    .accessibilityLabel(file.name)
            } else if failed {
                ContentUnavailableView("Can’t Show This Image", systemImage: "photo")
            } else {
                ProgressView()
            }
        }
        .task(id: file.url) {
            let url = file.url
            // Large enough for a deep zoom on any iPhone, bounded for memory.
            image = await Task.detached(priority: .userInitiated) { ImageLoading.downsampled(url, maxPixels: 4096) }.value
            failed = image == nil
        }
    }
}

struct ZoomableImage: UIViewRepresentable {
    let image: UIImage

    func makeUIView(context: Context) -> ZoomingScrollView {
        let view = ZoomingScrollView()
        view.imageView.image = image
        return view
    }

    func updateUIView(_ view: ZoomingScrollView, context: Context) {
        if view.imageView.image !== image {
            view.imageView.image = image
            view.setNeedsLayout()
        }
    }
}

final class ZoomingScrollView: UIScrollView, UIScrollViewDelegate {
    let imageView = UIImageView()
    private var laidOutSize: CGSize = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        decelerationRate = .fast
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unused") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = imageView.image, bounds.width > 0, bounds.height > 0 else { return }
        if laidOutSize != bounds.size {
            laidOutSize = bounds.size
            zoomScale = 1
            let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
            imageView.frame = CGRect(origin: .zero, size: CGSize(width: image.size.width * fit, height: image.size.height * fit))
            contentSize = imageView.frame.size
            minimumZoomScale = 1
            maximumZoomScale = max(4, 1 / fit)
        }
        center(imageView)
    }

    private func center(_ view: UIView) {
        let x = max(0, (bounds.width - view.frame.width) / 2)
        let y = max(0, (bounds.height - view.frame.height) / 2)
        contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

    func scrollViewDidZoom(_ scrollView: UIScrollView) { center(imageView) }

    @objc private func doubleTapped(_ recognizer: UITapGestureRecognizer) {
        if zoomScale > minimumZoomScale * 1.01 {
            setZoomScale(minimumZoomScale, animated: true)
        } else {
            let point = recognizer.location(in: imageView)
            let scale = min(maximumZoomScale, 3)
            let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
            zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
        }
    }
}
